import Foundation

/// Decides which model the server runs: downloads it, loads it, tests its speed, and remembers the choice.
/// The current model keeps serving while another downloads.
@MainActor
final class ModelRunner: ObservableObject {
    enum Activity: Equatable {
        case downloading(Model, Double), checking(Model), loading(Model)
    }

    /// What was asked for and isn't running yet. It outlives a relaunch, so a long download carries on.
    private enum Goal: Codable {
        case best, model(Model)
    }

    static let slowest = 5.0  // tokens/s written; the automatic check passes over models slower than this

    @Published private(set) var serving: Model?
    @Published private(set) var activity: Activity? { didSet { report() } }
    @Published private(set) var problem: String?
    @Published private(set) var speeds: [String: Double]  // tokens/s written on this phone, by model id
    @Published private(set) var added: [Model]
    let store: ModelStore
    private let server: Server
    private let defaults: UserDefaults
    private let memory: UInt64
    private var task: Task<Void, Never>?

    init(store: ModelStore, server: Server, defaults: UserDefaults = .standard,
         memory: UInt64 = ProcessInfo.processInfo.physicalMemory) {
        (self.store, self.server, self.defaults, self.memory) = (store, server, defaults, memory)
        speeds = defaults.dictionary(forKey: "speeds") as? [String: Double] ?? [:]
        added = Self.read("added", from: defaults) ?? []
    }

    /// Runs the last model, then whatever was still being fetched. On a phone that has neither, `first`
    /// (the id of a listed model, or "best") decides; without it, the app waits for someone to choose.
    func start(first: String?) {
        let last: Model? = Self.read("current", from: defaults)
        let current = last.map { last in Model.catalog.first { $0 == last } ?? last }  // an update may have changed its details
        var goal: Goal? = Self.read("goal", from: defaults)
        if current == nil && goal == nil, let first {
            goal = Model.catalog.first { $0.id == first }.map { .model($0) } ?? .best
        }
        begin {
            if let current, self.store.has(current), !self.closesApp(current) {
                try? await self.load(current)
            }
            if let goal { await self.pursue(goal) }
            else if self.serving == nil, let current {
                self.problem = "\(current.title) did not start. Choose a model."
            }
        }
    }

    func choose(_ model: Model) {
        attempts[model.id] = nil
        if model.bytes == nil && !added.contains(model) {
            added.removeAll { $0.id == model.id }
            added.append(model)
            write(added, "added")
        }
        begin { await self.pursue(.model(model)) }
    }

    func chooseBest() { begin { await self.pursue(.best) } }

    func cancel() {
        write(Goal?.none, "goal")
        task?.cancel()
    }

    func delete(_ model: Model) {
        guard model != serving else { return }
        store.delete(model)
        added.removeAll { $0.id == model.id }
        write(added, "added")
    }

    /// The tested models that should run on this phone, best first.
    var suitable: [Model] {
        Model.catalog.filter { $0.fits(memory: memory) && !closesApp($0) && (speeds[$0.id] ?? Self.slowest) >= Self.slowest }
    }

    func fits(_ model: Model) -> Bool { model.fits(memory: memory) }

    /// Runs one job at a time: a new one waits until the cancelled one has stopped.
    private func begin(_ job: @escaping () async -> Void) {
        let previous = task
        previous?.cancel()
        task = Task {
            await previous?.value
            if Task.isCancelled { return }
            problem = nil
            await job()
            activity = nil
        }
    }

    private func pursue(_ goal: Goal) async {
        write(goal, "goal")
        let candidates: [Model]
        switch goal {
        case .model(let model): candidates = [model]
        case .best: candidates = suitable.filter { store.hasSpace(for: $0) }
        }
        var reason = "no tested model fits this phone's memory and free storage"
        for model in candidates {
            if closesApp(model) {
                reason = "\(model.title) closed the app while loading, twice. It is probably too big for this phone."
                continue
            }
            let isNew = !store.has(model)
            do {
                try await fetch(model)
            } catch {
                // Keep the goal: the download carries on at the next launch or the next try.
                if !Task.isCancelled { problem = "\(model.title): \(error.localizedDescription)" }
                return
            }
            if Task.isCancelled { return }
            do {
                try await load(model)
                if case .best = goal, (speeds[model.id] ?? Self.slowest) < Self.slowest, model != candidates.last {
                    reason = "too slow"
                    continue
                }
                write(Goal?.none, "goal")
                return
            } catch {
                reason = "\(model.title): \(error.localizedDescription)"
                if isNew { store.delete(model) }
            }
        }
        write(Goal?.none, "goal")
        problem = reason
        if serving == nil, let last: Model = Self.read("current", from: defaults), store.has(last), !closesApp(last) {
            try? await load(last)
        }
    }

    private func fetch(_ model: Model) async throws {
        if store.has(model) { return }
        activity = .downloading(model, 0)
        var shown = 0.0
        let store = store
        try await Task.detached {
            try await store.fetch(model) { fraction in
                guard fraction - shown >= 0.005 || fraction >= 1 else { return }
                shown = fraction
                Task { @MainActor in
                    guard case .downloading(model, _) = self.activity else { return }
                    self.activity = fraction < 1 ? .downloading(model, fraction) : .checking(model)
                }
            }
        }.cancellable()
    }

    /// Swaps the server to this model and, the first time, measures it. A hot phone slows itself down,
    /// so what it manages then says nothing about the model and isn't kept.
    private func load(_ model: Model) async throws {
        activity = .loading(model)
        serving = nil
        attempts[model.id, default: 0] += 1
        let path = store.file(for: model).path
        let measure = speeds[model.id] == nil
        let speed: Double?
        do {
            speed = try await server.replaceEngine {
                let engine = try Engine(path: path)
                return (engine, measure ? try engine.writingSpeed() : nil)
            }
        } catch {
            attempts[model.id] = nil  // it failed politely, so there is no crash to guard against
            throw error
        }
        attempts[model.id] = nil
        ran.insert(model.id)
        if let speed, !Self.isHot {
            speeds[model.id] = speed
            defaults.set(speeds, forKey: "speeds")
        }
        serving = model
        write(model, "current")
    }

    /// iOS closes an app that uses too much memory without telling it. A model that was being loaded
    /// the last two times the app closed, and has never run here, is taken to be too big.
    private func closesApp(_ model: Model) -> Bool { !ran.contains(model.id) && (attempts[model.id] ?? 0) >= 2 }

    private static var isHot: Bool {
        [.serious, .critical].contains(ProcessInfo.processInfo.thermalState)
    }

    /// The models that have loaded and answered on this phone.
    private var ran: Set<String> {
        get { Set(defaults.stringArray(forKey: "ran") ?? []) }
        set { defaults.set(Array(newValue), forKey: "ran") }
    }

    private var attempts: [String: Int] {
        get { defaults.dictionary(forKey: "attempts") as? [String: Int] ?? [:] }
        set {
            defaults.set(newValue, forKey: "attempts")
            defaults.synchronize()  // the app may be about to be closed
        }
    }

    private func report() {
        switch activity {
        case .downloading(let model, let fraction): server.setActivity("downloading", model.id, fraction)
        case .checking(let model): server.setActivity("checking", model.id, nil)
        case .loading(let model): server.setActivity("loading", model.id, nil)
        case nil: server.setActivity(nil, nil, nil)
        }
    }

    private static func read<T: Decodable>(_ key: String, from defaults: UserDefaults) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private func write<T: Encodable>(_ value: T?, _ key: String) {
        defaults.set(value.flatMap { try? JSONEncoder().encode($0) }, forKey: key)
    }
}

private extension Task where Failure == Error {
    /// The task's value; cancelling the caller cancels the task.
    func cancellable() async throws -> Success {
        try await withTaskCancellationHandler { try await value } onCancel: { cancel() }
    }
}
