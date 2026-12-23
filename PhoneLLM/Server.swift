import Foundation
import Network

/// A minimal OpenAI-compatible HTTP server on the phone's loopback interface, so it is reachable
/// only through the USB cable (usbmux port forwarding), never over Wi-Fi.
///   GET  /health, GET /v1/models, POST /v1/chat/completions (stream: true gets one SSE chunk)
final class Server {
    private let listener: NWListener
    private let engine: Engine
    private let work = DispatchQueue(label: "inference")  // one completion at a time
    private let onEvent: (String) -> Void

    init(engine: Engine, port: UInt16, onEvent: @escaping (String) -> Void) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params)
        self.engine = engine
        self.onEvent = onEvent
    }

    func start() {
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            self?.receive(connection, buffer: Data())
        }
        listener.start(queue: .global())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Request(buffer) {
                // Only completions wait their turn; /health must answer while one runs, or the
                // watchdog takes a long generation for a hung app and relaunches it.
                if request.path == "/v1/chat/completions" {
                    self.work.async { self.respond(connection, to: request) }
                } else {
                    self.respond(connection, to: request)
                }
            } else if done || error != nil || buffer.count > 8 << 20 {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    private func respond(_ connection: NWConnection, to request: Request) {
        let (status, type, body): (Int, String, Data)
        switch (request.method, request.path) {
        case ("GET", "/health"):
            (status, type, body) = (200, "application/json", json(["status": "ok", "model": engine.modelName, "context": Int(engine.contextSize)]))
        case ("GET", "/v1/models"):
            (status, type, body) = (200, "application/json", json(["object": "list", "data": [
                ["id": engine.modelName, "object": "model", "owned_by": "iphone"]]]))
        case ("POST", "/v1/chat/completions"):
            (status, type, body) = chat(request.body)
        default:
            (status, type, body) = (404, "application/json", json(["error": ["message": "not found"]]))
        }
        var head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: \(type)\r\n"
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func chat(_ body: Data) -> (Int, String, Data) {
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
            return (500, "application/json", json(["error": ["message": "\(error)"]]))
        }
    }

    private func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    }
}

/// An HTTP/1.1 request, once its headers and Content-Length bytes of body have arrived.
struct Request {
    let method: String
    let path: String
    let body: Data

    init?(_ data: Data) {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[..<end.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ")
        guard start.count >= 2 else { return nil }
        var length = 0
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "content-length" {
                length = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        guard data.count - end.upperBound >= length else { return nil }
        method = String(start[0])
        path = String(start[1].split(separator: "?")[0])
        body = data[end.upperBound..<(end.upperBound + length)]
    }
}
