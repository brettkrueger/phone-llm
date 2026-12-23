import SwiftUI

@main
struct PhoneLLMApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 16) {
                Text("Phone LLM").font(.largeTitle).bold()
                Text(state.status).font(.headline).multilineTextAlignment(.center)
                Text("Requests served: \(state.served)")
                Text(state.last).font(.footnote).foregroundStyle(.secondary)
                Text("Keep this app open: iOS pauses it in the background.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding()
            .onAppear {
                UIApplication.shared.isIdleTimerDisabled = true
                state.start()
            }
        }
    }
}

final class AppState: ObservableObject {
    static let port: UInt16 = 8080
    @Published var status = "Loading model…"
    @Published var served = 0
    @Published var last = ""
    private var server: Server?

    func start() {
        guard server == nil else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            guard let path = Bundle.main.paths(forResourcesOfType: "gguf", inDirectory: nil).first else {
                self.set(status: "No model in the app bundle")
                return
            }
            do {
                let engine = try Engine(path: path)
                let server = try Server(engine: engine, port: Self.port) { event in
                    DispatchQueue.main.async {
                        self.served += 1
                        self.last = event
                    }
                }
                server.start()
                DispatchQueue.main.async { self.server = server }
                self.set(status: "Serving \(engine.modelName)\non 127.0.0.1:\(Self.port) (USB only)")
            } catch {
                self.set(status: "Failed: \(error)")
            }
        }
    }

    private func set(status: String) {
        DispatchQueue.main.async { self.status = status }
    }
}
