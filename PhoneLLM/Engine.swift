import Foundation
import Jinja
import llama

enum EngineError: LocalizedError {
    case load, context, promptTooLong(Int), template(String)

    var errorDescription: String? {
        switch self {
        case .load: "the model did not load"
        case .context: "llama.cpp could not run the model"
        case .promptTooLong(let tokens): "the prompt is too long (\(tokens) tokens)"
        case .template(let reason): "the model's chat template did not work: \(reason)"
        }
    }
}

/// One llama.cpp model and context; generates one completion at a time.
final class Engine {
    /// How the supported models mark their reasoning.
    private static let thinkOpen = ["<think>", "<|channel>"]
    private static let thinkClose = ["</think>", "<channel|>"]
    let modelName: String
    let contextSize: Int32
    private let model: OpaquePointer
    private let context: OpaquePointer
    private let vocab: OpaquePointer
    private let template: Template

    init(path: String, contextSize: Int32 = 8192) throws {
        llama_backend_init()
        var modelParams = llama_model_default_params()
        modelParams.n_gpu_layers = 99
        modelParams.load_mode = LLAMA_LOAD_MODE_MMAP_MLOCK  // keep the weights resident so iOS doesn't page them out while idle
        guard let model = llama_model_load_from_file(path, modelParams) else { throw EngineError.load }
        do {
            template = try Engine.template(of: model)
        } catch {
            llama_model_free(model)
            throw error
        }
        var contextParams = llama_context_default_params()
        contextParams.n_ctx = UInt32(contextSize)
        contextParams.n_batch = 512
        guard let context = llama_init_from_model(model, contextParams) else {
            llama_model_free(model)
            throw EngineError.context
        }
        self.model = model
        self.context = context
        self.vocab = llama_model_get_vocab(model)
        self.contextSize = contextSize
        self.modelName = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    }

    deinit {
        llama_free(context)
        llama_model_free(model)
    }

    private static func template(of model: OpaquePointer) throws -> Template {
        guard let source = llama_model_chat_template(model, nil) else { throw EngineError.template("the file has none") }
        do {
            return try Template(String(cString: source), with: .init(lstripBlocks: true, trimBlocks: true))
        } catch {
            throw EngineError.template("\(error)")
        }
    }

    /// The chat formatted with the model's own template, ready for the assistant's reply.
    /// Models that can't reason, or can't be stopped from it, ignore `thinking`.
    func prompt(for messages: [(role: String, content: String)], thinking: Bool) throws -> String {
        let chat = messages.map { Value.object(["role": .string($0.role), "content": .string($0.content)]) }
        do {
            return try template.render([
                "messages": .array(chat), "add_generation_prompt": .boolean(true), "enable_thinking": .boolean(thinking),
                "bos_token": .string(special(llama_vocab_bos(vocab))), "eos_token": .string(special(llama_vocab_eos(vocab)))])
        } catch {
            throw EngineError.template("\(error)")
        }
    }

    private func special(_ token: llama_token) -> String {
        token == LLAMA_TOKEN_NULL ? "" : String(decoding: piece(token, special: true), as: UTF8.self)
    }

    struct Completion {
        let text: String
        let promptTokens: Int
        let completionTokens: Int
        let seconds: Double
        let promptSeconds: Double
        let generationSeconds: Double
    }

    /// Only the text after any reasoning is returned: empty if maxTokens ran out first.
    func complete(prompt: String, maxTokens: Int, temperature: Float) throws -> Completion {
        let start = Date()
        llama_memory_clear(llama_get_memory(context), true)
        var tokens = tokenize(prompt)
        guard tokens.count + 8 < Int(contextSize) else { throw EngineError.promptTooLong(tokens.count) }

        let sampler = llama_sampler_chain_init(llama_sampler_chain_default_params())
        defer { llama_sampler_free(sampler) }
        if temperature <= 0 {
            llama_sampler_chain_add(sampler, llama_sampler_init_greedy())
        } else {
            llama_sampler_chain_add(sampler, llama_sampler_init_top_k(40))
            llama_sampler_chain_add(sampler, llama_sampler_init_top_p(0.95, 1))
            llama_sampler_chain_add(sampler, llama_sampler_init_temp(temperature))
            llama_sampler_chain_add(sampler, llama_sampler_init_dist(UInt32.max))
        }

        let promptStart = DispatchTime.now().uptimeNanoseconds
        var position = 0
        while position < tokens.count {
            let end = min(position + 512, tokens.count)
            let status = tokens[position..<end].withUnsafeMutableBufferPointer {
                llama_decode(context, llama_batch_get_one($0.baseAddress, Int32($0.count)))
            }
            if status != 0 { throw EngineError.context }
            position = end
        }

        llama_synchronize(context)  // decode returns before the GPU finishes; wait so promptEnd is real
        let promptEnd = DispatchTime.now().uptimeNanoseconds
        var bytes: [UInt8] = []
        var reasoning = Engine.endsInsideReasoning(prompt)
        var generated = 0
        while generated < maxTokens && tokens.count + generated < Int(contextSize) - 1 {
            var token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocab, token) { break }
            let marker = String(decoding: piece(token, special: true), as: UTF8.self)
            if Engine.thinkOpen.contains(marker) {
                reasoning = true
            } else if Engine.thinkClose.contains(marker) {
                reasoning = false
            } else if !reasoning {
                bytes += piece(token)
            }
            generated += 1
            if llama_decode(context, llama_batch_get_one(&token, 1)) != 0 { break }
        }
        let generationEnd = DispatchTime.now().uptimeNanoseconds
        let text = String(decoding: bytes, as: UTF8.self)
        return Completion(text: text.trimmingCharacters(in: .whitespacesAndNewlines), promptTokens: tokens.count,
                          completionTokens: generated, seconds: Date().timeIntervalSince(start),
                          promptSeconds: Double(promptEnd - promptStart) / 1e9,
                          generationSeconds: Double(generationEnd - promptEnd) / 1e9)
    }

    /// Tokens/s written after a prompt of a few hundred tokens.
    func writingSpeed() throws -> Double {
        let text = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 40) + "\nWrite a long story about this fox."
        let c = try complete(prompt: prompt(for: [(role: "user", content: text)], thinking: false), maxTokens: 48, temperature: 0)
        return Double(c.completionTokens) / max(c.generationSeconds, 0.001)
    }

    private static func endsInsideReasoning(_ prompt: String) -> Bool {
        let end = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return thinkOpen.contains { end.hasSuffix($0) }
    }

    private func tokenize(_ prompt: String) -> [llama_token] {
        // Some templates write the start token themselves; llama_tokenize adds it too.
        let start = special(llama_vocab_bos(vocab))
        let text = llama_vocab_get_add_bos(vocab) && !start.isEmpty && prompt.hasPrefix(start)
            ? String(prompt.dropFirst(start.count)) : prompt
        let count = Int32(text.utf8.count) + 16
        var tokens = [llama_token](repeating: 0, count: Int(count))
        let n = llama_tokenize(vocab, text, Int32(text.utf8.count), &tokens, count, true, true)
        return Array(tokens.prefix(Int(max(n, 0))))
    }

    private func piece(_ token: llama_token, special: Bool = false) -> [UInt8] {
        var buffer = [CChar](repeating: 0, count: 64)
        var n = llama_token_to_piece(vocab, token, &buffer, 64, 0, special)
        if n < 0 {
            buffer = [CChar](repeating: 0, count: Int(-n))
            n = llama_token_to_piece(vocab, token, &buffer, -n, 0, special)
        }
        return buffer.prefix(Int(max(n, 0))).map { UInt8(bitPattern: $0) }
    }
}
