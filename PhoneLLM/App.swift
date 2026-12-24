import SwiftUI

@main
struct PhoneLLMApp: App {
    @Environment(\.scenePhase) private var phase
    @StateObject private var state = AppState()
    @StateObject private var dimmer = Dimmer()
    @AppStorage("tailscale") private var tailscale = false
    @State private var confirmNewToken = false

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 16) {
                Text("Phone LLM").font(.largeTitle).bold()
                if let runner = state.runner {
                    ModelStatus(runner: runner, dimmer: dimmer)
                } else {
                    Text(state.failure ?? "Starting…").font(.headline).multilineTextAlignment(.center)
                }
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
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded { dimmer.wake() })
            .overlay {
                if dimmer.isDimmed {
                    Color.black.ignoresSafeArea().onTapGesture { dimmer.wake() }
                        .accessibilityLabel("Screen dimmed. Tap to wake.").accessibilityAddTraits(.isButton)
                }
            }
            .statusBarHidden(dimmer.isDimmed)
            .persistentSystemOverlays(dimmer.isDimmed ? .hidden : .automatic)
            .onAppear { state.start(tailnet: tailscale) }
            .onChange(of: phase, initial: true) { _, phase in
                if phase == .active {
                    UIApplication.shared.isIdleTimerDisabled = true
                    dimmer.wake()
                } else {
                    dimmer.stop()
                }
            }
        }
    }
}

/// The model in use, what the app is doing about another one, and the way to change it.
private struct ModelStatus: View {
    @ObservedObject var runner: ModelRunner
    let dimmer: Dimmer
    @State private var choosing = false

    var body: some View {
        VStack(spacing: 8) {
            if let model = runner.serving {
                Text(verbatim: "Serving \(model.title)\non 127.0.0.1:\(AppState.port) (USB)").font(.headline)
            } else if runner.activity == nil {
                Text("No model").font(.headline)
            }
            switch runner.activity {
            case .downloading(let model, let fraction):
                ProgressView(value: fraction) {
                    Text("Downloading \(model.title) over Wi-Fi: \(Int(fraction * 100))%").font(.footnote)
                }
                Button("Stop") { runner.cancel() }.font(.footnote)
            case .checking(let model): ProgressView("Checking \(model.title)…")
            case .loading(let model): ProgressView("Loading \(model.title)…")
            case nil: EmptyView()
            }
            if let problem = runner.problem {
                Text(problem).font(.footnote).foregroundStyle(.red)
            }
            Button(runner.serving == nil ? "Choose a model" : "Change model") { choosing = true }.buttonStyle(.bordered)
        }
        .multilineTextAlignment(.center)
        .sheet(isPresented: $choosing) { ModelPicker(runner: runner) }
        .onChange(of: choosing, initial: true) { _, open in dimmer.isHeld = open }
    }
}

@MainActor
final class AppState: ObservableObject {
    static let port: UInt16 = 8080
    @Published var runner: ModelRunner?
    @Published var failure: String?
    @Published var served = 0
    @Published var last = ""
    @Published var tailnetAddress: String?
    private var server: Server?

    func setTailnet(enabled: Bool) {
        server?.setTailnet(enabled: enabled)
    }

    func start(tailnet: Bool) {
        guard server == nil else { return }
        do {
            let server = try Server(port: Self.port, token: Token.current, onTailnet: { address in
                DispatchQueue.main.async { self.tailnetAddress = address }
            }) { event in
                DispatchQueue.main.async {
                    self.served += 1
                    self.last = event
                }
            }
            let runner = ModelRunner(store: try ModelStore(), server: server)
            server.start()
            server.setTailnet(enabled: tailnet)
            // phone-llm-deploy passes PHONE_LLM_MODEL as -firstModel.
            runner.start(first: UserDefaults.standard.string(forKey: "firstModel"))
            (self.server, self.runner) = (server, runner)
        } catch {
            failure = "Failed: \(error.localizedDescription)"
        }
    }
}
