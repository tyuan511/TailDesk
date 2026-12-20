import AppKit
import Observation

@MainActor @Observable
final class SoftwareUpdater {
    enum Phase { case idle, checking, current, available, downloading, verifying, ready, installing, failed }
    private(set) var phase: Phase = .idle
    private(set) var release: AppUpdateInfo?
    private(set) var progress = 0.0
    private(set) var error: String?
    private(set) var lastCheck: Date?
    private let defaults: UserDefaults
    private var prepared: PreparedUpdate?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var running = false

    var source: UpdateSource {
        didSet {
            guard source != oldValue else { return }
            defaults.set(source.rawValue, forKey: "updates.source")
            resetSelection()
        }
    }
    var includePreviews: Bool {
        didSet {
            guard includePreviews != oldValue else { return }
            defaults.set(includePreviews, forKey: "updates.preview")
            resetSelection()
        }
    }
    var automaticChecks: Bool {
        didSet {
            defaults.set(automaticChecks, forKey: "updates.check")
            if !automaticChecks { installOnQuit = false }
            reschedule()
        }
    }
    var installOnQuit: Bool {
        didSet {
            defaults.set(installOnQuit, forKey: "updates.install")
            if installOnQuit && phase == .available { download() }
        }
    }
    var busy: Bool { [.checking, .downloading, .verifying, .installing].contains(phase) }
    var canInstall: Bool { prepared != nil && phase != .installing }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        source = UpdateSource(rawValue: defaults.string(forKey: "updates.source") ?? "") ?? .github
        includePreviews = defaults.object(forKey: "updates.preview") as? Bool ?? HostEnvironment.appVersion.contains("-")
        let enabled = defaults.object(forKey: "updates.check") as? Bool ?? true
        automaticChecks = enabled
        installOnQuit = enabled && defaults.bool(forKey: "updates.install")
        lastCheck = defaults.object(forKey: "updates.lastCheck") as? Date
        if let previous = defaults.string(forKey: "updates.installError") {
            error = previous
            phase = .failed
            defaults.removeObject(forKey: "updates.installError")
        }
    }

    func start() {
        running = true
        reschedule()
    }

    private func reschedule() {
        timer?.cancel()
        guard running, automaticChecks else { return }
        timer = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(8))
                while !Task.isCancelled {
                    guard self != nil else { return }
                    self?.checkIfDue()
                    try await Task.sleep(for: .seconds(3600))
                }
            } catch { return }
        }
    }

    private func checkIfDue() {
        guard automaticChecks, Date().timeIntervalSince(lastCheck ?? .distantPast) >= 12 * 3600 else { return }
        check()
    }

    private func resetSelection() {
        cancel()
        prepared?.discard()
        prepared = nil
        release = nil
        lastCheck = nil
        defaults.removeObject(forKey: "updates.lastCheck")
        phase = .idle
        if running && automaticChecks { check() }
    }

    func cancel() {
        generation += 1
        operation?.cancel()
        operation = nil
        progress = 0
        error = nil
        phase = prepared != nil ? .ready : (release != nil ? .available : .idle)
    }

    func check() {
        guard !busy, prepared == nil else { return }
        cancel()
        phase = .checking
        release = nil
        let token = generation, route = source, previews = includePreviews
        operation = Task { [weak self] in
            do {
                let result = try await UpdateChecker.check(source: route, current: HostEnvironment.appVersion, includePreviews: previews)
                guard let self, self.generation == token else { return }
                self.release = result
                self.lastCheck = Date()
                self.defaults.set(self.lastCheck, forKey: "updates.lastCheck")
                self.phase = result == nil ? .current : .available
                if result != nil && self.installOnQuit { self.download() }
            } catch {
                self?.fail(error, token: token)
            }
        }
    }

    private func fail(_ failure: Error, token: Int) {
        guard token == generation else { return }
        error = failure.localizedDescription
        phase = .failed
    }

    func download() {
        guard !busy, prepared == nil, let item = release else { return }
        cancel()
        phase = .downloading
        let token = generation, route = source
        operation = Task { [weak self] in
            do {
                let archive = try await UpdateChecker.download(item, source: route) { [weak self] fraction in
                    Task { @MainActor in
                        guard let self, self.generation == token, self.phase == .downloading else { return }
                        self.progress = max(self.progress, fraction)
                    }
                }
                guard let self, self.generation == token else { return }
                self.progress = 1
                self.phase = .verifying
                let target = Bundle.main.bundleURL
                let update = try await Task.detached(priority: .utility) {
                    try UpdateInstaller.stage(archive, item: item, destination: target)
                }.value
                guard self.generation == token else { update.discard(); return }
                self.prepared = update
                self.phase = .ready
            } catch {
                self?.fail(error, token: token)
            }
        }
    }

    func installAndRestart() {
        guard let update = prepared, !busy else { return }
        phase = .installing
        do {
            try UpdateInstaller.install(update, restart: true)
            prepared = nil
            NSApp.terminate(nil)
        } catch {
            if case UpdateFailure.rollback = error { prepared = nil }
            fail(error, token: generation)
        }
    }

    func finishOnQuit(canInstall: Bool) {
        running = false
        timer?.cancel()
        cancel()
        guard let update = prepared else { return }
        prepared = nil
        guard installOnQuit, canInstall else { update.discard(); return }
        do {
            try UpdateInstaller.install(update, restart: false)
        } catch {
            defaults.set(error.localizedDescription, forKey: "updates.installError")
            update.discard()
        }
    }
}
