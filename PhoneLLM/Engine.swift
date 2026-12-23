import Foundation
import llama

enum EngineError: Error {
    case load, context, promptTooLong(Int), template
}

/// One llama.cpp model and context; generates one completion at a time.
final class Engine {
    private static let chatML = UnsafePointer<CChar>(strdup("chatml")!)
    let modelName: String
    let contextSize: Int32
    private let model: OpaquePointer
    private let context: OpaquePointer
    private let vocab: OpaquePointer

    init(path: String, contextSize: Int32 = 8192) throws {
        llama_backend_init()
        var modelParams = llama_model_default_params()
        modelParams.n_gpu_layers = 99
        modelParams.load_mode = LLAMA_LOAD_MODE_MMAP_MLOCK  // keep the weights resident so iOS doesn't page them out while idle
        guard let model = llama_model_load_from_file(path, modelParams) else { throw EngineError.load }
        var contextParams = llama_context_default_params()
        contextParams.n_ctx = UInt32(contextSize)
        contextParams.n_batch = 512
        guard let context = llama_init_from_model(model, contextParams) else { throw EngineError.context }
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

    /// The chat formatted with the model's template (ChatML if the model's isn't recognized),
    /// ready for the assistant's reply. An opened think block makes it reason; an empty one makes it answer directly.
    func prompt(for messages: [(role: String, content: String)], thinking: Bool) throws -> String {
        let roles = messages.map { strdup($0.role) }
        let contents = messages.map { strdup($0.content) }
        defer { (roles + contents).forEach { free($0) } }
        var chat = zip(roles, contents).map { llama_chat_message(role: UnsafePointer($0), content: UnsafePointer($1)) }
        let size = 4096 + messages.reduce(0) { $0 + 2 * $1.content.utf8.count + $1.role.utf8.count + 64 }
        var buffer = [CChar](repeating: 0, count: size)
        var length: Int32 = -1
        let templates: [UnsafePointer<CChar>?] = [llama_model_chat_template(model, nil), Engine.chatML]
        for template in templates {
            length = llama_chat_apply_template(template, &chat, chat.count, true, &buffer, Int32(size))
            if length >= 0 { break }
        }
        guard length >= 0 && length <= size else { throw EngineError.template }
        var text = String(decoding: buffer[0..<Int(length)].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        text += thinking ? "<think>\n" : "<think>\n\n</think>\n\n"
        return text
    }

    struct Completion {
        let text: String
        let promptTokens: Int
        let completionTokens: Int
        let seconds: Double
        let promptSeconds: Double
        let generationSeconds: Double
    }

    /// With thinking on, only the text after the reasoning is returned: empty if maxTokens ran out first.
    func complete(prompt: String, thinking: Bool, maxTokens: Int, temperature: Float) throws -> Completion {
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
        var generated = 0
        while generated < maxTokens && tokens.count + generated < Int(contextSize) - 1 {
            var token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocab, token) { break }
            bytes += piece(token)
            generated += 1
            if llama_decode(context, llama_batch_get_one(&token, 1)) != 0 { break }
        }
        let generationEnd = DispatchTime.now().uptimeNanoseconds
        var text = String(decoding: bytes, as: UTF8.self)
        if let close = text.range(of: "</think>") {
            text = String(text[close.upperBound...])
        } else if thinking {
            text = ""
        }
        return Completion(text: text.trimmingCharacters(in: .whitespacesAndNewlines), promptTokens: tokens.count,
                          completionTokens: generated, seconds: Date().timeIntervalSince(start),
                          promptSeconds: Double(promptEnd - promptStart) / 1e9,
                          generationSeconds: Double(generationEnd - promptEnd) / 1e9)
    }

    private func tokenize(_ text: String) -> [llama_token] {
        let count = Int32(text.utf8.count) + 16
        var tokens = [llama_token](repeating: 0, count: Int(count))
        let n = llama_tokenize(vocab, text, Int32(text.utf8.count), &tokens, count, true, true)
        return Array(tokens.prefix(Int(max(n, 0))))
    }

    private func piece(_ token: llama_token) -> [UInt8] {
        var buffer = [CChar](repeating: 0, count: 64)
        var n = llama_token_to_piece(vocab, token, &buffer, 64, 0, false)
        if n < 0 {
            buffer = [CChar](repeating: 0, count: Int(-n))
            n = llama_token_to_piece(vocab, token, &buffer, -n, 0, false)
        }
        return buffer.prefix(Int(max(n, 0))).map { UInt8(bitPattern: $0) }
    }
}
