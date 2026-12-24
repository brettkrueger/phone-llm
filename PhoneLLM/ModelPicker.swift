import SwiftUI

/// The list of models: the tested ones, any added by link, and the automatic check.
struct ModelPicker: View {
    @ObservedObject var runner: ModelRunner
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var picked: Model?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button("Find the best for this phone") {
                        runner.chooseBest()
                        dismiss()
                    }
                } footer: {
                    Text("Downloads the best tested model that fits this phone, loads it and times it. Moves on to the next one if it fails or is too slow.")
                }
                Section("Tested, best first") {
                    ForEach(Model.catalog) { row($0) }
                }
                if !runner.added.isEmpty {
                    Section("Added by link") {
                        ForEach(runner.added) { row($0) }
                    }
                }
                Section {
                    TextField("https://huggingface.co/…/model.gguf", text: $link)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    Button("Download and use") {
                        guard let model = Model(link: link) else { return }
                        link = ""
                        runner.choose(model)
                        dismiss()
                    }
                    .disabled(Model(link: link) == nil)
                } header: {
                    Text("Another model")
                } footer: {
                    Text("A link to a single .gguf file that llama.cpp can run. Not tested with this app.")
                }
            }
            .navigationTitle("Models")
            .toolbar { Button("Done") { dismiss() } }
            .confirmationDialog(picked.map { "Use \($0.title)?" } ?? "", isPresented: .init(
                get: { picked != nil }, set: { if !$0 { picked = nil } }), titleVisibility: .visible, presenting: picked) { model in
                Button(runner.store.has(model) ? "Use it" : "Download and use it") {
                    runner.choose(model)
                    dismiss()
                }
            } message: { model in
                Text(runner.fits(model) ? "Requests wait while the model changes."
                     : "It is probably too big for this phone. iOS may close the app while it loads.")
            }
        }
    }

    private func row(_ model: Model) -> some View {
        Button { if model != runner.serving { picked = model } } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.title).foregroundStyle(Color.primary)
                    Text(details(model)).font(.caption).foregroundStyle(Color.secondary)
                }
                Spacer()
                if model == runner.serving {
                    Image(systemName: "checkmark").accessibilityLabel("In use")
                } else if model == runner.suitable.first {
                    Text("Best fit").font(.caption).bold()
                } else if !runner.fits(model) {
                    Text("Too big").font(.caption).foregroundStyle(Color.secondary)
                }
            }
        }
        .swipeActions {
            if model != runner.serving && (runner.store.has(model) || model.bytes == nil) {
                Button("Delete", role: .destructive) { runner.delete(model) }
            }
        }
    }

    private func details(_ model: Model) -> String {
        var parts: [String] = []
        if let bytes = model.bytes { parts.append(bytes.formatted(.byteCount(style: .file))) }
        parts.append(model.note)
        if let speed = runner.speeds[model.id] { parts.append(String(format: "%.0f tokens/s here", speed)) }
        if runner.store.has(model) { parts.append("downloaded") }
        return parts.joined(separator: " · ")
    }
}
