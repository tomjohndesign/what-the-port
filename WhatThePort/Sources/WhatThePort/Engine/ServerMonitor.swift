import Combine
import Foundation

@MainActor
final class ServerMonitor: ObservableObject {
    @Published private(set) var servers: [Server] = [] {
        didSet {
            for port in servers.map(\.port).sorted() where portColorIndices[port] == nil {
                portColorIndices[port] = portColorIndices.count
            }
            updateMenuBar()
        }
    }
    /// What the menu bar icon shows, published only when it changes.
    let menuBar = MenuBarIconState()
    /// Keep port identities stable across reordering, filtering, and restarts.
    private var portColorIndices: [Int: Int] = [:]
    @Published private(set) var hasScanned = false
    @Published private(set) var systemMemory: SystemMemory?
    /// Whole-Mac CPU, as a share of all cores.
    @Published private(set) var systemCPU: Double?
    /// Memory by app for everything that isn't a dev server, largest first.
    @Published private(set) var otherApps: [AppMemory] = []
    @Published var allowlist: Set<String> = ServerMonitor.defaultAllowlist
    /// Set from outside the popover (e.g. a notification's Details button).
    @Published var pendingRoute: PopoverRoute?

    /// Off in the `wtp` terminal UI, so it never duplicates the menu bar app's
    /// notifications or automatic clean up.
    var handlesAlerts = true

    /// Someone is looking at the servers: the popover is open, or `wtp` runs.
    /// Container stats then follow the scan interval; otherwise every 5 seconds,
    /// since each sample makes the engine read its VM's cgroups.
    var isWatched = false {
        didSet { updateContainerSampling() }
    }

    private func updateContainerSampling() {
        let scanInterval = max(defaults.double(forKey: Preferences.scanInterval), 1)
        engine.containerMonitor.setSampleInterval(isWatched ? scanInterval : max(scanInterval, 5))
    }

    var minPort: Int = 3000
    var maxPort: Int = 65535

    static let defaultAllowlist: Set<String> = [
        "node", "npm", "npx", "deno", "bun",
        "Python", "python", "python3", "uvicorn", "gunicorn", "flask", "django",
        "ruby", "rails", "puma", "unicorn",
        "php", "php-fpm",
        "java", "gradle", "mvn",
        "go", "air",
        "cargo", "rustc",
        "dotnet",
        "beam.smp", "elixir", "mix",
        "nginx", "httpd", "apache",
        "postgres", "mysql", "redis-server", "mongod",
        "docker-proxy",
    ]

    let github = GitHubLookup()
    let disk = WorkspaceDisk()
    private let engine = ScanEngine()
    private let appUsage = AppUsageScanner()
    private let cpuSampler = SystemCPUSampler()
    private let queue = DispatchQueue(label: "com.whattheport.scan", qos: .utility)
    private var timer: Timer?
    private var timerInterval: TimeInterval = 0
    private var isScanning = false
    private var defaultsObserver: AnyCancellable?
    /// Servers we've already acted on in Clean up (notified or auto-stopped).
    private var handledCleanUps = Set<String>()

    init() {
        let defaults = UserDefaults.standard
        if let saved = defaults.array(forKey: "allowlist") as? [String] { allowlist = Set(saved) }
        let savedMin = defaults.integer(forKey: "minPort")
        let savedMax = defaults.integer(forKey: "maxPort")
        let low = savedMin > 0 ? min(max(savedMin, 1), 65535) : minPort
        let high = savedMax > 0 ? min(max(savedMax, 1), 65535) : maxPort
        minPort = min(low, high)
        maxPort = max(low, high)
    }

    // MARK: - Preferences

    private var defaults: UserDefaults { .standard }

    /// Memory above which a server needs attention.
    var alertThreshold: UInt64 {
        let gigabytes = defaults.double(forKey: Preferences.thresholdGB)
        return UInt64((gigabytes > 0 ? gigabytes : 2) * Format.gigabyte)
    }

    var idleThreshold: TimeInterval { TimeInterval(max(defaults.integer(forKey: Preferences.cleanUpIdleHours), 1)) * 3600 }
    var longRunningThreshold: TimeInterval { TimeInterval(max(defaults.integer(forKey: Preferences.cleanUpRunningDays), 1)) * 86400 }
    var cleanUpMode: Preferences.CleanUpMode { Preferences.CleanUpMode(rawValue: defaults.string(forKey: Preferences.cleanUpMode) ?? "") ?? .ask }

    private var scanConfig: ScanConfig {
        ScanConfig(minPort: minPort, maxPort: maxPort, allowlist: allowlist,
                   protected: Set(defaults.stringArray(forKey: Preferences.protectedProcesses) ?? Preferences.defaultProtected),
                   linkClaude: defaults.bool(forKey: Preferences.linkClaude),
                   linkCodex: defaults.bool(forKey: Preferences.linkCodex),
                   linkConductor: defaults.bool(forKey: Preferences.linkConductor),
                   linkPane: defaults.bool(forKey: Preferences.linkPane),
                   showBranches: defaults.bool(forKey: Preferences.showBranches),
                   showBranchPrefixes: defaults.bool(forKey: Preferences.showBranchPrefixes),
                   showContainers: defaults.bool(forKey: Preferences.showContainers))
    }

    // MARK: - Scanning

    func start() {
        guard timer == nil else { return }
        scan()
        scheduleTimer()
        // Settings changes (scan interval, thresholds, integrations) apply on the next scan.
        defaultsObserver = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.scheduleTimer()
                    self?.updateContainerSampling()
                    self?.updateMenuBar()
                    self?.objectWillChange.send()
                }
            }
    }

    private func scheduleTimer() {
        let interval = max(defaults.double(forKey: Preferences.scanInterval), 1)
        guard interval != timerInterval else { return }
        timerInterval = interval
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.scan() }
        }
    }

    func scan() {
        guard !isScanning else { return }
        isScanning = true
        let config = scanConfig
        queue.async { [engine, appUsage, cpuSampler] in
            let result = engine.scan(config)
            let system = ProcessInspector.systemMemory()
            let cpu = cpuSampler.sample()
            let apps = AppUsageScanner.excludingContainers(appUsage.scan(excluding: Set(result.flatMap { $0.processStarts.keys })), servers: result)
            Task { @MainActor in
                self.servers = result
                self.systemMemory = system
                if let cpu { self.systemCPU = cpu }
                self.otherApps = apps
                self.hasScanned = true
                self.isScanning = false
                if self.handlesAlerts {
                    AlertCenter.shared.evaluate(result, threshold: self.alertThreshold)
                    self.handleCleanUp()
                }
                // Keep previews and PRs roughly fresh in the background (no-op when disabled).
                result.forEach { self.github.refresh($0, maxAge: 300) }
                self.disk.refreshForList(result)
            }
        }
    }

    /// Runs a scan synchronously. Used by snapshot mode.
    /// For `wtp list`, which exits after one look. Containers are measured off
    /// the scan queue, so a scan has to give their list and two stats samples
    /// time to arrive. Waits only when a runtime is being watched. Returns the
    /// runtimes that never answered.
    func scanForOneLook(timeout: TimeInterval = 3) -> [String] {
        engine.containerMonitor.setSampleInterval(1)
        scanNow()
        let watched = queue.sync { engine.containerMonitor.watchedRuntimes }
        guard !watched.isEmpty else {
            // CPU is measured between two scans.
            usleep(500_000)
            scanNow()
            return []
        }
        let deadline = Date().addingTimeInterval(timeout)
        var states = engine.containerMonitor.snapshot(watched)
        while Date() < deadline, !states.values.allSatisfy(\.isSettled) {
            usleep(100_000)
            states = engine.containerMonitor.snapshot(watched)
        }
        scanNow()
        return states.filter { $0.value.listedAt == nil || $0.value.listFailing }.keys.map(\.name).sorted()
    }

    func scanNow() {
        let config = scanConfig
        servers = queue.sync { engine.scan(config) }
        systemMemory = ProcessInspector.systemMemory()
        if let cpu = queue.sync(execute: { cpuSampler.sample() }) { systemCPU = cpu }
        let excluded = Set(servers.flatMap { $0.processStarts.keys })
        otherApps = AppUsageScanner.excludingContainers(queue.sync { appUsage.scan(excluding: excluded) }, servers: servers)
        hasScanned = true
    }

    // MARK: - Derived

    var totalMemory: UInt64 { ServerResources(servers).memory }
    var totalCPU: Double { ServerResources(servers).cpu }
    /// Servers' CPU as a share of the whole Mac, comparable with `systemCPU`.
    var serversShareOfCPU: Double { totalCPU / Double(max(ProcessInfo.processInfo.activeProcessorCount, 1)) }
    var needsAttention: Bool { servers.contains { $0.status(alertThreshold: alertThreshold) == .attention } }

    private func updateMenuBar() {
        menuBar.update(count: servers.count, needsAttention: needsAttention)
    }

    func server(port: Int) -> Server? { servers.first { $0.port == port } }

    func colorIndex(for port: Int) -> Int { portColorIndices[port] ?? 0 }

    func status(of server: Server) -> ServerStatus { server.status(alertThreshold: alertThreshold) }

    /// A paused server was kept on purpose, so it's never suggested or auto-stopped.
    func cleanUpReason(for server: Server) -> CleanUpReason? {
        Self.cleanUpReason(for: server, mode: cleanUpMode, idleThreshold: idleThreshold, longRunningThreshold: longRunningThreshold,
                           deletedWorktree: defaults.bool(forKey: Preferences.cleanUpDeletedWorktree))
    }

    nonisolated static func cleanUpReason(for server: Server, mode: Preferences.CleanUpMode, idleThreshold: TimeInterval,
                              longRunningThreshold: TimeInterval, deletedWorktree: Bool) -> CleanUpReason? {
        guard !server.isProtected, !server.isPaused, mode != .off else { return nil }
        // A container's traffic can stay inside its compose network, where the
        // Mac never sees it, so idle and uptime don't say it's unused. Only a
        // leak is listed, and leaks are never preselected or stopped automatically.
        if server.container != nil {
            return server.isLeaking() ? .leaking(UInt64(max(server.memoryGrowth, 0))) : nil
        }
        if !server.cwdExists {
            return deletedWorktree ? .worktreeDeleted : nil
        }
        if server.idleFor >= idleThreshold { return .idle(server.idleFor) }
        // Long-running servers actively serving traffic or using CPU are never flagged for clean up.
        if let uptime = server.uptime, uptime >= longRunningThreshold,
           server.connections == 0, server.cpu < 2, server.idleFor >= 10 * 60 {
            return .longRunning(uptime)
        }
        if server.isLeaking() { return .leaking(UInt64(max(server.memoryGrowth, 0))) }
        return nil
    }

    /// Servers worth suggesting in Clean up. Leaking ones are listed but not
    /// preselected, since they're usually still in use.
    var cleanUpCandidates: [(server: Server, reason: CleanUpReason)] {
        servers.compactMap { server in cleanUpReason(for: server).map { (server, $0) } }
    }

    var suggestedCleanUpCount: Int {
        cleanUpCandidates.filter { !$0.reason.isLeak }.count
    }

    // MARK: - Automatic clean up

    /// In Ask mode, tells you once when servers start qualifying. In Automatic
    /// mode, stops them. Leaking servers are never stopped automatically.
    private func handleCleanUp() {
        let candidates = cleanUpCandidates.filter { !$0.reason.isLeak }
        let keys = Set(candidates.map { key(for: $0.server) })
        let fresh = candidates.filter { !handledCleanUps.contains(key(for: $0.server)) }
        handledCleanUps.formIntersection(keys)
        guard !fresh.isEmpty else { return }
        fresh.forEach { handledCleanUps.insert(key(for: $0.server)) }

        let notify = defaults.bool(forKey: Preferences.cleanUpNotify)
        switch cleanUpMode {
        case .off:
            return
        case .ask:
            if notify { AlertCenter.shared.announceCleanUp(fresh.map(\.server), stopped: false) }
        case .automatic:
            Usage.record(.autoCleanUp)
            stop(fresh.map(\.server))
            if notify { AlertCenter.shared.announceCleanUp(fresh.map(\.server), stopped: true) }
        }
    }

    private func key(for server: Server) -> String { server.identityKey }

    // MARK: - Actions

    /// Containers stop through their runtime, never by signalling its helper.
    func stop(_ server: Server) {
        if let container = server.container {
            DockerEngine.stop(container) { [weak self] _ in self?.scan() }
        } else {
            ProcessControl.stop(server) { [weak self] in self?.scan() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.scan() }
    }

    /// Stops each container or process once, however many ports it publishes.
    func stop(_ servers: [Server]) {
        var seen = Set<String>()
        for server in servers where seen.insert(server.container?.id ?? String(server.rootPid)).inserted {
            stop(server)
        }
    }

    func restart(_ server: Server, completion: ((Bool) -> Void)? = nil) {
        if let container = server.container {
            engine.containerMonitor.forgetStart(of: container)
            DockerEngine.restart(container) { [weak self] ok in
                self?.engine.containerMonitor.forgetStart(of: container)
                self?.scan()
                completion?(ok)
            }
        } else {
            ProcessControl.restart(server) { [weak self] ok in
                self?.scan()
                completion?(ok)
            }
        }
    }

    /// Restart reruns the launch command, or for containers asks the runtime.
    func canRestart(_ server: Server) -> Bool {
        server.container != nil || (server.launch.flatMap(ProcessControl.launchSpec(for:)) != nil && server.cwdExists)
    }

    func pause(_ servers: [Server]) {
        var seen = Set<String>()
        for server in servers where !server.isPaused && seen.insert(server.container?.id ?? String(server.rootPid)).inserted {
            togglePause(server)
        }
    }

    func togglePause(_ server: Server) {
        // Containers pause through their runtime, like Stop. All of them share
        // the helper's pid, so they're matched by container, not by process.
        if let container = server.container {
            let done: (Bool) -> Void = { [weak self] _ in self?.scan() }
            if server.isPaused { DockerEngine.resume(container, completion: done) } else { DockerEngine.pause(container, completion: done) }
            for index in servers.indices where servers[index].container?.id == container.id {
                servers[index].isPaused = !server.isPaused
            }
            return
        }
        if server.isPaused { ProcessControl.resume(server) } else { ProcessControl.pause(server) }
        // Show it now rather than at the next scan. Ports served by one process pause together.
        for index in servers.indices where servers[index].rootPid == server.rootPid {
            servers[index].isPaused = !server.isPaused
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.scan() }
    }

    // MARK: - Ports and processes

    func setPortRange(min low: Int, max high: Int) {
        let clampedLow = Swift.min(Swift.max(low, 1), 65535)
        let clampedHigh = Swift.min(Swift.max(high, 1), 65535)
        minPort = Swift.min(clampedLow, clampedHigh)
        maxPort = Swift.max(clampedLow, clampedHigh)
        defaults.set(minPort, forKey: "minPort")
        defaults.set(maxPort, forKey: "maxPort")
        scan()
    }

    func addToAllowlist(_ process: String) {
        allowlist.insert(process)
        saveAllowlist()
    }

    func removeFromAllowlist(_ process: String) {
        allowlist.remove(process)
        saveAllowlist()
    }

    func resetAllowlist() {
        allowlist = Self.defaultAllowlist
        saveAllowlist()
    }

    private func saveAllowlist() {
        defaults.set(Array(allowlist), forKey: "allowlist")
        scan()
    }
}

/// The menu bar icon's inputs. Unlike the monitor, it publishes only when they
/// change, so the icon isn't redrawn on every scan.
@MainActor
final class MenuBarIconState: ObservableObject {
    @Published private(set) var count = 0
    @Published private(set) var needsAttention = false

    func update(count: Int, needsAttention: Bool) {
        // Assigning an equal value would still publish.
        if count != self.count { self.count = count }
        if needsAttention != self.needsAttention { self.needsAttention = needsAttention }
    }
}
