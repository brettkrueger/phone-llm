import Foundation
import Network

/// A minimal OpenAI-compatible HTTP server. It listens on the phone's loopback interface, reachable
/// through the USB cable (usbmux port forwarding), and, when turned on, on the phone's Tailscale
/// address, where every request needs the access token. It never listens on Wi-Fi or cellular.
/// Loopback has two ports: `port` asks for no token, and `port + 1` does, for a Mac that shares
/// the phone with other machines.
///   GET  /health, GET /v1/models, POST /v1/chat/completions (stream: true gets one SSE chunk),
///   GET  /token (on `port` only: hands the access token to the Mac on the cable)
final class Server: @unchecked Sendable {
    private static let maxHead = 64 << 10
    private static let maxBody = 1 << 20
    private static let requestTimeout = 30.0  // seconds for a whole request to arrive
    private let port: UInt16
    private let listener: NWListener
    private let sharedListener: NWListener
    private let state = NSLock()  // guards the two below
    private var engine: Engine?
    private var activity: [String: Any]?
    private let token: () -> String?
    private let onTailnet: (String?) -> Void
    private let tailnetQueue = DispatchQueue(label: "tailnet")  // guards the four below
    private var tailnetEnabled = false
    private var tailnetAddress: String?
    private var tailnetListener: NWListener?
    private var tailnetTimer: DispatchSourceTimer?
    private let work = DispatchQueue(label: "inference")  // one completion at a time
    private let onEvent: (String) -> Void
    private let heat: () -> ProcessInfo.ThermalState
    private var lastCompletion = Date.distantPast  // only used on the work queue

    /// onTailnet gets the Tailscale address when the server starts answering there, nil when it stops.
    init(port: UInt16, token: @escaping () -> String?, onTailnet: @escaping (String?) -> Void,
         heat: @escaping () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState },
         onEvent: @escaping (String) -> Void) throws {
        listener = try Server.listener(on: "127.0.0.1", port: port)
        sharedListener = try Server.listener(on: "127.0.0.1", port: port + 1)
        self.port = port
        self.token = token
        self.onTailnet = onTailnet
        self.onEvent = onEvent
        self.heat = heat
    }

    /// Swaps the model once the running completion is done. The old one is freed first: two don't fit in memory.
    func replaceEngine<T>(_ make: @escaping () throws -> (Engine, T)) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            work.async {
                self.state.withLock { self.engine = nil }
                continuation.resume(with: Result {
                    let (engine, value) = try make()
                    self.state.withLock { self.engine = engine }
                    return value
                })
            }
        }
    }

    /// What /health reports besides the model being served.
    func setActivity(_ name: String?, _ model: String?, _ progress: Double?) {
        var activity: [String: Any]?
        if let name, let model {
            activity = ["status": name, "model": model]
            if let progress { activity?["percent"] = Int(progress * 100) }
        }
        state.withLock { self.activity = activity }
    }

    private static func listener(on address: String, port: UInt16) throws -> NWListener {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port)!)
        params.allowLocalEndpointReuse = true
        return try NWListener(using: params)
    }

    func start() {
        accept(on: listener, needsToken: false)
        listener.start(queue: .global())
        accept(on: sharedListener, needsToken: true)
        sharedListener.start(queue: .global())

        // Tailscale can connect, drop or change address at any time, so keep checking.
        let timer = DispatchSource.makeTimerSource(queue: tailnetQueue)
        timer.schedule(deadline: .now(), repeating: 5)
        timer.setEventHandler { [weak self] in self?.updateTailnetListener() }
        timer.resume()
        tailnetQueue.async { self.tailnetTimer = timer }
    }

    private func accept(on listener: NWListener, needsToken: Bool) {
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            let timeout = DispatchWorkItem { connection.cancel() }
            DispatchQueue.global().asyncAfter(deadline: .now() + Server.requestTimeout, execute: timeout)
            self?.receive(connection, buffer: Data(), needsToken: needsToken, timeout: timeout)
        }
    }

    func setTailnet(enabled: Bool) {
        tailnetQueue.async {
            self.tailnetEnabled = enabled
            self.updateTailnetListener()
        }
    }

    private func updateTailnetListener() {
        let address = tailnetEnabled ? Server.findTailnetAddress() : nil
        if address == tailnetAddress && (address == nil || tailnetListener != nil) { return }
        tailnetListener?.cancel()
        tailnetListener = nil
        tailnetAddress = address
        onTailnet(nil)
        guard let address, let listener = try? Server.listener(on: address, port: port) else { return }
        accept(on: listener, needsToken: true)
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, listener === self.tailnetListener else { return }
            switch state {
            case .ready:
                self.onTailnet(address)
            case .waiting, .failed:
                listener.cancel()
                self.tailnetListener = nil  // the timer tries again
                self.onTailnet(nil)
            default:
                break
            }
        }
        tailnetListener = listener
        listener.start(queue: tailnetQueue)
    }

    /// This device's Tailscale IPv4 address: one in 100.64.0.0/10 on a VPN interface.
    /// (Cellular carriers use that range too, but not on a utun interface.)
    private static func findTailnetAddress() -> String? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return nil }
        defer { freeifaddrs(first) }
        for entry in sequence(first: first, next: { $0?.pointee.ifa_next }) {
            guard let interface = entry?.pointee, let sockaddr = interface.ifa_addr,
                  sockaddr.pointee.sa_family == sa_family_t(AF_INET),
                  String(cString: interface.ifa_name).hasPrefix("utun") else { continue }
            let address = sockaddr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            if address & 0xffc0_0000 == 0x6440_0000 {
                return [24, 16, 8, 0].map { String((address >> $0) & 0xff) }.joined(separator: ".")
            }
        }
        return nil
    }

    private func allows(_ request: Request) -> Bool {
        guard let token = token(), !token.isEmpty, let sent = request.bearerToken else { return false }
        let (a, b) = (Array(token.utf8), Array(sent.utf8))
        return a.count == b.count && zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0  // same time wherever they differ
    }

    private func receive(_ connection: NWConnection, buffer: Data, needsToken: Bool, timeout: DispatchWorkItem) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            let request = Request(buffer)
            if let request {
                // Refused as soon as the headers are in, so a stranger can't fill the phone's memory.
                if needsToken && !self.allows(request) {
                    self.send(connection, 401, "application/json", self.json(["error": ["message": "missing or wrong access token"]]))
                    return
                }
                if request.length > Server.maxBody {
                    self.send(connection, 413, "application/json", self.json(["error": ["message": "request body over 1 MB"]]))
                    return
                }
            }
            if let request, request.body != nil {
                timeout.cancel()
                if !needsToken && request.method == "GET" && request.path == "/token" {
                    self.send(connection, 200, "text/plain", Data(((self.token() ?? "") + "\n").utf8))
                    return
                }
                // Only completions wait their turn; /health must answer while one runs, or the
                // watchdog takes a long generation for a hung app and relaunches it.
                if request.path == "/v1/chat/completions" {
                    self.work.async {
                        self.coolDown()
                        self.respond(connection, to: request)
                        self.lastCompletion = Date()
                    }
                } else {
                    self.respond(connection, to: request)
                }
            } else if done || error != nil || (request == nil && buffer.count > Server.maxHead) {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer, needsToken: needsToken, timeout: timeout)
            }
        }
    }

    /// On a hot phone, leaves a gap after the last completion, until the phone has cooled or the gap is over.
    private func coolDown() {
        while Date().timeIntervalSince(lastCompletion) < Server.rest(at: heat()) { Thread.sleep(forTimeInterval: 0.5) }
    }

    private static func rest(at heat: ProcessInfo.ThermalState) -> TimeInterval {
        switch heat {
        case .serious: 10
        case .critical: 30
        default: 0
        }
    }

    private func respond(_ connection: NWConnection, to request: Request) {
        let (status, type, body): (Int, String, Data)
        let (engine, activity) = state.withLock { (self.engine, self.activity) }
        switch (request.method, request.path) {
        case ("GET", "/health"):
            (status, type, body) = (200, "application/json", json(health(engine, activity)))
        case ("GET", "/v1/models"):
            (status, type, body) = (200, "application/json", json(["object": "list", "data":
                engine.map { [["id": $0.modelName, "object": "model", "owned_by": "iphone"]] } ?? []]))
        case ("POST", "/v1/chat/completions"):
            if let engine {
                (status, type, body) = chat(request.body ?? Data(), engine)
            } else {
                (status, type, body) = (503, "application/json", json(["error": ["message": "no model is loaded yet; see /health"]]))
            }
        default:
            (status, type, body) = (404, "application/json", json(["error": ["message": "not found"]]))
        }
        send(connection, status, type, body)
    }

    private func send(_ connection: NWConnection, _ status: Int, _ type: String, _ body: Data) {
        var head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: \(type)\r\n"
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }

    /// "ok" once a model answers, whatever else the app is doing; otherwise what it is busy with.
    private func health(_ engine: Engine?, _ activity: [String: Any]?) -> [String: Any] {
        guard let engine else { return activity ?? ["status": "no model"] }
        var health: [String: Any] = ["status": "ok", "model": engine.modelName, "context": Int(engine.contextSize)]
        health["next"] = activity
        if Server.rest(at: heat()) > 0 { health["hot"] = true }
        return health
    }

    private func chat(_ body: Data, _ engine: Engine) -> (Int, String, Data) {
        guard let req = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let raw = req["messages"] as? [[String: Any]] else {
            return (400, "application/json", json(["error": ["message": "expected a JSON body with messages"]]))
        }
        let messages = raw.map { m -> (role: String, content: String) in
            let content: String
            if let text = m["content"] as? String {
                content = text
            } else if let parts = m["content"] as? [[String: Any]] {
                content = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            } else {
                content = ""
            }
            return (m["role"] as? String ?? "user", content)
        }
        let maxTokens = req["max_tokens"] as? Int ?? req["max_completion_tokens"] as? Int ?? 512
        let temperature = (req["temperature"] as? NSNumber)?.floatValue ?? 0.7
        let thinking = req["thinking"] as? Bool ?? false
        do {
            let prompt = try engine.prompt(for: messages, thinking: thinking)
            let c = try engine.complete(prompt: prompt, maxTokens: maxTokens, temperature: temperature)
            onEvent(String(format: "%d tokens in %.1fs (%.1f tok/s)", c.completionTokens, c.seconds,
                           Double(c.completionTokens) / max(c.seconds, 0.001)))
            let id = "chatcmpl-\(UUID().uuidString.prefix(12))"
            let created = Int(Date().timeIntervalSince1970)
            let usage = ["prompt_tokens": c.promptTokens, "completion_tokens": c.completionTokens,
                         "total_tokens": c.promptTokens + c.completionTokens]
            let timings: [String: Any] = [
                "prompt_n": c.promptTokens, "prompt_ms": c.promptSeconds * 1000,
                "prompt_per_second": Double(c.promptTokens) / max(c.promptSeconds, 0.001),
                "predicted_n": c.completionTokens, "predicted_ms": c.generationSeconds * 1000,
                "predicted_per_second": Double(c.completionTokens) / max(c.generationSeconds, 0.001)]
            if req["stream"] as? Bool == true {
                let chunk = json(["id": id, "object": "chat.completion.chunk", "created": created,
                                  "model": engine.modelName, "timings": timings, "choices": [[
                                      "index": 0, "delta": ["role": "assistant", "content": c.text],
                                      "finish_reason": "stop"]]])
                return (200, "text/event-stream", Data("data: ".utf8) + chunk + Data("\n\ndata: [DONE]\n\n".utf8))
            }
            return (200, "application/json", json(["id": id, "object": "chat.completion", "created": created,
                                                   "model": engine.modelName, "usage": usage, "timings": timings, "choices": [[
                                                       "index": 0, "finish_reason": "stop",
                                                       "message": ["role": "assistant", "content": c.text]]]]))
        } catch {
            return (500, "application/json", json(["error": ["message": error.localizedDescription]]))
        }
    }

    private func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    }
}

/// An HTTP/1.1 request, once its headers have arrived. The body is nil until all of it is here.
struct Request {
    let method: String
    let path: String
    let bearerToken: String?
    let length: Int
    let body: Data?

    init?(_ data: Data) {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[..<end.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ")
        guard start.count >= 2 else { return nil }
        var length = 0
        var bearer: String?
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "content-length" {
                length = max(0, Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0)
            }
            if parts.count == 2, parts[0].lowercased() == "authorization" {
                let words = parts[1].split(separator: " ")
                if words.count == 2, words[0].lowercased() == "bearer" { bearer = String(words[1]) }
            }
        }
        method = String(start[0])
        path = String(start[1].prefix { $0 != "?" })
        bearerToken = bearer
        self.length = length
        body = data.count - end.upperBound >= length ? data[end.upperBound..<(end.upperBound + length)] : nil
    }
}
