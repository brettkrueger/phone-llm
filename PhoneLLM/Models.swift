import CryptoKit
import Foundation

/// A GGUF file the app can download and run.
struct Model: Codable, Identifiable, Equatable {
    let id: String  // the file name without .gguf; also the model name the API reports
    let title: String
    let url: URL
    let bytes: Int64?  // nil for a model added by link
    var onDisk: Int64?  // how much of it is only read from storage as needed: Gemma's per-layer embeddings
    let sha256: String?
    let note: String

    static func == (a: Model, b: Model) -> Bool { a.id == b.id }

    /// The tested models, best average score first: the automatic check offers the first one that suits the phone.
    /// The README's Benchmarks section says how they were scored.
    static let catalog: [Model] = [
        listed("Qwen3.5 4B", "unsloth/Qwen3.5-4B-GGUF", "e87f176479d0855a907a41277aca2f8ee7a09523", "Qwen3.5-4B-Q4_K_M",
               2_740_937_888, "00fe7986ff5f6b463e62455821146049db6f9313603938a70800d1fb69ef11a4", "math 92%, instructions 85%, Apache 2.0"),
        listed("Granite 4.1 3B", "unsloth/granite-4.1-3b-GGUF", "5b88826e4b80789548180f8faab39c5cf68772c9", "granite-4.1-3b-Q4_K_M",
               2_099_502_400, "ac08a622126e1feec0e3ae6b08505c8ecdd90d9d4002f07ac8820fd6169eb979", "math 89%, instructions 79%, Apache 2.0"),
        listed("Gemma 4 E4B", "unsloth/gemma-4-E4B-it-qat-GGUF", "8c5a9e4fd5482e2be20fe0bf013b4c262a8f4265", "gemma-4-E4B-it-qat-UD-Q4_K_XL",
               4_215_695_776, "df0fd4ee07072c607c29a0a1cb4f98918426cca12f45a2776bdd6ee6d09a4de3", "math 84%, instructions 82%, Apache 2.0", onDisk: 1_590_000_000),
        listed("MiniCPM5 2B", "openbmb/MiniCPM5-2B-GGUF", "8ad02b786ab81e33d465e1c80562640c55ab2877", "MiniCPM5-2B-Q4_K_M",
               1_561_318_368, "ec2d5801640099e97d8d7e8003ad4d81f336e757811f03a26173dddf386602fd", "math 77%, instructions 82%, Apache 2.0"),
        listed("Gemma 4 E2B", "unsloth/gemma-4-E2B-it-qat-GGUF", "66a399f68ddd113b06dff02fca9523e55465d11d", "gemma-4-E2B-it-qat-UD-Q4_K_XL",
               2_620_370_976, "e531007218dfab990486a5de7676a6932d6ea8dea233d1f698d7c21cf8a16889", "math 73%, instructions 75%, Apache 2.0", onDisk: 1_320_000_000),
        listed("LFM3 1.7B", "LiquidAI/LFM3-1.7B-GGUF", "cd0c74c575b5c416f3011b5b4c298077f26ca8c2", "LFM3-1.7B-Q4_K_M",
               1_099_627_808, "3793e1e6e2266919d6e015287221b41100175a98eddaba92e111aed3b05c93c4", "math 80%, instructions 67%, LFM Open License 1.0"),
        listed("Qwen3.5 2B", "unsloth/Qwen3.5-2B-GGUF", "f6d5376be1edb4d416d56da11e5397a961aca8ae", "Qwen3.5-2B-Q4_K_M",
               1_280_835_840, "aaf42c8b7c3cab2bf3d69c355048d4a0ee9973d48f16c731c0520ee914699223", "math 64%, instructions 62%, Apache 2.0"),
        listed("Qwen3.5 0.8B", "unsloth/Qwen3.5-0.8B-GGUF", "6ab461498e2023f6e3c1baea90a8f0fe38ab64d0", "Qwen3.5-0.8B-Q4_K_M",
               532_517_120, "bd258782e35f7f458f8aced1adc053e6e92e89bc735ba3be89d38a06121dc517", "math 50%, instructions 59%, Apache 2.0"),
    ]

    private static func listed(_ title: String, _ repo: String, _ commit: String, _ file: String, _ bytes: Int64,
                               _ sha256: String, _ note: String, onDisk: Int64? = nil) -> Model {
        var model = Model(id: file, title: title, url: URL(string: "https://huggingface.co/\(repo)/resolve/\(commit)/\(file).gguf")!,
                          bytes: bytes, sha256: sha256, note: note)
        model.onDisk = onDisk
        return model
    }

    /// A model from a pasted link to a .gguf file; a link to its Hugging Face page works too.
    init?(link: String) {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: text), parts.scheme == "https", parts.host?.isEmpty == false else { return nil }
        if parts.host == "huggingface.co" { parts.path = parts.path.replacingOccurrences(of: "/blob/", with: "/resolve/") }
        guard let url = parts.url, url.pathExtension.lowercased() == "gguf" else { return nil }
        let name = url.deletingPathExtension().lastPathComponent
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/") else { return nil }
        self.init(id: name, title: name, url: url, bytes: nil, sha256: nil, note: "Added by link, not tested")
    }

    init(id: String, title: String, url: URL, bytes: Int64?, sha256: String?, note: String) {
        (self.id, self.title, self.url, self.bytes, self.sha256, self.note) = (id, title, url, bytes, sha256, note)
    }

    /// Whether the weights should fit in this much memory with room left for the context, the app and iOS.
    /// A 6 GB iPhone gets models that keep up to about 2.9 GB loaded. It is only an estimate: the app then loads the model to find out.
    func fits(memory: UInt64) -> Bool {
        guard let bytes else { return true }
        return Double(bytes - (onDisk ?? 0)) + 0.7e9 <= 0.65 * Double(memory)
    }
}

enum ModelError: LocalizedError {
    case http(Int), checksum, incomplete, noSpace

    var errorDescription: String? {
        switch self {
        case .http(let status): "the download was refused (HTTP \(status))"
        case .checksum: "the downloaded file is damaged"
        case .incomplete: "the download stopped early"
        case .noSpace: "not enough free storage"
        }
    }
}

/// Downloaded models, one file each. A partial download is kept and resumed.
final class ModelStore {
    let folder: URL
    private let session: URLSessionConfiguration

    init(folder: URL = URL.applicationSupportDirectory.appending(path: "models")) throws {
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var url = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        session = .ephemeral
        session.allowsExpensiveNetworkAccess = false  // Wi-Fi only
        session.waitsForConnectivity = true
        session.timeoutIntervalForRequest = 60
    }

    func file(for model: Model) -> URL { folder.appending(path: model.id + ".gguf") }
    private func partial(for model: Model) -> URL { folder.appending(path: model.id + ".part") }

    func has(_ model: Model) -> Bool { FileManager.default.fileExists(atPath: file(for: model).path) }

    func delete(_ model: Model) {
        try? FileManager.default.removeItem(at: file(for: model))
        try? FileManager.default.removeItem(at: partial(for: model))
    }

    /// Free storage once the model is downloaded would stay above 1 GB.
    func hasSpace(for model: Model) -> Bool {
        guard !has(model), let bytes = model.bytes else { return true }
        return bytes - size(partial(for: model)) + 1_000_000_000 <= freeSpace
    }

    private var freeSpace: Int64 {
        #if os(iOS)
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
        #else
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return Int64(values?.volumeAvailableCapacity ?? 0)
        #endif
    }

    private func size(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64) ?? 0
    }

    /// Downloads the model unless it is already here, and checks it. Progress runs from 0 to 1.
    func fetch(_ model: Model, progress: @escaping (Double) -> Void) async throws {
        if has(model) { return }
        guard hasSpace(for: model) else { throw ModelError.noSpace }
        let part = partial(for: model)
        if model.bytes == nil || size(part) != model.bytes {
            let download = Download(to: part, from: size(part), reserve: 1_000_000_000, free: freeSpace, progress: progress)
            try await download.run(model.url, configuration: session)
        }
        if let sha256 = model.sha256, try Self.sha256(of: part) != sha256 {
            try? FileManager.default.removeItem(at: part)
            throw ModelError.checksum
        }
        try FileManager.default.moveItem(at: part, to: file(for: model))
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while try autoreleasepool(invoking: {
            guard let data = try handle.read(upToCount: 8 << 20), !data.isEmpty else { return false }
            hash.update(data: data)
            return true
        }) {}
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// One download, appended to a file so that it can pick up where an earlier one stopped.
private final class Download: NSObject, URLSessionDataDelegate {
    private let destination: URL
    private var received: Int64
    private var expected: Int64 = 0
    private let reserve: Int64
    private let free: Int64
    private let progress: (Double) -> Void
    private var handle: FileHandle?
    private var failure: Error?
    private var continuation: CheckedContinuation<Void, Error>?

    init(to destination: URL, from offset: Int64, reserve: Int64, free: Int64, progress: @escaping (Double) -> Void) {
        (self.destination, self.received, self.reserve, self.free, self.progress) = (destination, offset, reserve, free, progress)
    }

    func run(_ url: URL, configuration: URLSessionConfiguration) async throws {
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if received > 0 { request.setValue("bytes=\(received)-", forHTTPHeaderField: "Range") }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 416 { try? FileManager.default.removeItem(at: destination) }  // the partial file is no use
            guard status == 200 || status == 206 else { throw ModelError.http(status) }
            if status == 200 { received = 0 }  // the whole file, not the rest of it
            if received == 0 { FileManager.default.createFile(atPath: destination.path, contents: nil) }
            expected = response.expectedContentLength > 0 ? received + response.expectedContentLength : 0
            guard response.expectedContentLength + reserve <= free else { throw ModelError.noSpace }
            handle = try FileHandle(forWritingTo: destination)
            try handle?.seekToEnd()
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try handle?.write(contentsOf: data)
            received += Int64(data.count)
            if expected > 0 { progress(Double(received) / Double(expected)) }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        if let error = failure ?? error {
            continuation?.resume(throwing: error)
        } else if expected > 0 && received != expected {
            continuation?.resume(throwing: ModelError.incomplete)
        } else {
            continuation?.resume()
        }
        continuation = nil
    }
}
