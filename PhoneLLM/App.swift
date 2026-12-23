import SwiftUI

@main
struct PhoneLLMApp: App {
    @StateObject private var state = AppState()
    @AppStorage("tailscale") private var tailscale = false
    @State private var confirmNewToken = false

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 16) {
                Text("Phone LLM").font(.largeTitle).bold()
                Text(state.status).font(.headline).multilineTextAlignment(.center)
                Text("Requests served: \(state.served)")
                Text(state.last).font(.footnote).foregroundStyle(.secondary)
                Toggle("Serve on Tailscale", isOn: $tailscale)
                    .onChange(of: tailscale) { _, on in state.setTailnet(enabled: on) }
                if tailscale {
                    Text(verbatim: state.tailnetAddress.map { "http://\($0):\(AppState.port)/v1" }
                         ?? "Waiting for Tailscale. Is it connected?")
                        .font(.footnote).textSelection(.enabled)
                    HStack {
                        Button("Copy token") { UIPasteboard.general.string = Token.current() }
                        Button("New token", role: .destructive) { confirmNewToken = true }
                    }
                    .buttonStyle(.bordered)
                    .confirmationDialog("The current token stops working.", isPresented: $confirmNewToken,
                                        titleVisibility: .visible) {
                        Button("Make a new token", role: .destructive) { Token.replace() }
                    }
                }
                Text("Keep this app open: iOS pauses it in the background.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding()
            .onAppear {
                UIApplication.shared.isIdleTimerDisabled = true
                state.start(tailnet: tailscale)
            }
        }
    }
}

final class AppState: ObservableObject {
    static let port: UInt16 = 8080
    @Published var status = "Loading model…"
    @Published var served = 0
    @Published var last = ""
    @Published var tailnetAddress: String?
    private var server: Server?
    private var tailnetEnabled = false

    func setTailnet(enabled: Bool) {
        tailnetEnabled = enabled
        server?.setTailnet(enabled: enabled)
    }

    func start(tailnet: Bool) {
        guard server == nil else { return }
        tailnetEnabled = tailnet
        DispatchQueue.global(qos: .userInitiated).async {
            guard let path = Bundle.main.paths(forResourcesOfType: "gguf", inDirectory: nil).first else {
                self.set(status: "No model in the app bundle")
                return
            }
            do {
                let engine = try Engine(path: path)
                let server = try Server(engine: engine, port: Self.port, token: Token.current, onTailnet: { address in
                    DispatchQueue.main.async { self.tailnetAddress = address }
                }) { event in
                    DispatchQueue.main.async {
                        self.served += 1
                        self.last = event
                    }
                }
                server.start()
                DispatchQueue.main.async {
                    self.server = server
                    server.setTailnet(enabled: self.tailnetEnabled)
                }
                self.set(status: "Serving \(engine.modelName)\non 127.0.0.1:\(Self.port) (USB)")
            } catch {
                self.set(status: "Failed: \(error)")
            }
        }
    }

    private func set(status: String) {
        DispatchQueue.main.async { self.status = status }
    }
}
