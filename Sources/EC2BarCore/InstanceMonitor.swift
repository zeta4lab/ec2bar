import Foundation
import Observation

@MainActor
@Observable
public final class InstanceMonitor {
    public private(set) var settings: AppSettings
    public private(set) var runtimeByID: [UUID: TargetRuntimeState] = [:]
    public private(set) var resolvedAWSCLI: String?
    public private(set) var lastSettingsError: String?
    public private(set) var isRefreshing = false
    public private(set) var costReportByProfile: [String: CostReport] = [:]
    public private(set) var isLoadingCost = false
    public private(set) var lastCostError: String?

    private let store: ConfigStore
    private let ec2Service: any EC2Service
    private let reachability: any ReachabilityChecking
    private let pricing: any PricingProviding
    private let costExplorer: any CostExploring
    private let cliResolver: @Sendable (String) -> String?
    private var loopTask: Task<Void, Never>?
    private var generationByID: [UUID: UInt64] = [:]
    private var nextGeneration: UInt64 = 0
    private var lastConfigModified: Date?

    public init(
        store: ConfigStore = ConfigStore(),
        ec2Service: any EC2Service = AWSClient(),
        reachability: any ReachabilityChecking = TCPReachability(),
        pricing: any PricingProviding = PricingService(),
        costExplorer: any CostExploring = CostExplorerService(),
        cliResolver: @escaping @Sendable (String) -> String? = { AWSCLIResolver.resolve(preferredPath: $0) },
        autoStart: Bool = true
    ) {
        self.store = store
        self.ec2Service = ec2Service
        self.reachability = reachability
        self.pricing = pricing
        self.costExplorer = costExplorer
        self.cliResolver = cliResolver

        do {
            self.settings = try store.load()
            self.lastConfigModified = Self.modificationDate(of: store.fileURL)
            self.lastSettingsError = nil
        } catch {
            self.settings = AppSettings()
            self.lastConfigModified = nil
            self.lastSettingsError = error.localizedDescription
        }

        self.resolvedAWSCLI = cliResolver(settings.awsCLIPath)

        if autoStart {
            startLoop(immediate: true)
        }
    }

    public var configFileURL: URL { store.fileURL }

    public var enabledTargets: [EC2Target] {
        settings.targets.filter(\.enabled)
    }

    public func runtime(for target: EC2Target) -> TargetRuntimeState {
        runtimeByID[target.id] ?? TargetRuntimeState()
    }

    public func resolvedSSHHost(for target: EC2Target) -> String? {
        let rt = runtime(for: target)
        return target.resolvedSSHHost(publicIP: rt.publicIP, privateIP: rt.privateIP)
    }

    public func canOpenSSH(for target: EC2Target) -> Bool {
        let rt = runtime(for: target)
        guard rt.state == .running, resolvedSSHHost(for: target) != nil else { return false }
        return target.checkSSHReachability ? rt.reachable : true
    }

    // MARK: - Menu Bar Presentation

    public var menuBarSymbol: String {
        let active = enabledTargets
        guard !active.isEmpty else { return "⚪️" }
        if active.count == 1, let single = active.first {
            return runtime(for: single).symbol(checkReachability: single.checkSSHReachability)
        }

        let states = active.map { ($0, runtime(for: $0)) }
        if states.contains(where: { $1.state.isTransitioning || ($1.state == .running && $0.checkSSHReachability && !$1.reachable) }) {
            return "🟡"
        }
        if states.contains(where: { $1.lastError != nil }) {
            return "🔴"
        }
        if states.contains(where: { $1.state == .running }) {
            return "🟢"
        }
        if states.allSatisfy({ $1.state == .stopped }) {
            return "⚪️"
        }
        return "⚫️"
    }

    public var menuBarTitle: String {
        let active = enabledTargets
        guard !active.isEmpty else { return "\(menuBarSymbol) ec2bar" }
        if active.count == 1, let single = active.first {
            return "\(menuBarSymbol) \(single.displayName)"
        }

        let runningCount = active.filter { runtime(for: $0).state == .running }.count
        if runningCount > 0 {
            return "\(menuBarSymbol) \(runningCount)/\(active.count)"
        }
        return "\(menuBarSymbol) ec2bar"
    }

    // MARK: - Polling Loop

    public func startLoop(immediate: Bool = true) {
        loopTask?.cancel()
        guard !enabledTargets.isEmpty else {
            loopTask = nil
            return
        }

        loopTask = Task { [weak self] in
            if !immediate {
                guard let self else { return }
                let delay = self.pollInterval()
                try? await Task.sleep(for: .seconds(delay))
            }
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshAll()
                let delay = self.pollInterval()
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    public func stopLoop() {
        loopTask?.cancel()
        loopTask = nil
    }

    /// Adaptive polling interval across all enabled targets.
    public func pollInterval() -> Double {
        let active = enabledTargets
        guard !active.isEmpty else { return 60 }

        var interval: Double = 60
        for target in active {
            let rt = runtime(for: target)
            if rt.state.isTransitioning {
                return 5
            }
            if rt.state == .running && target.checkSSHReachability && !rt.reachable {
                interval = min(interval, 10)
            } else if rt.lastError != nil {
                interval = min(interval, 30)
            }
        }
        return interval
    }

    // MARK: - Refresh & Actions

    public func refreshAll() async {
        await refresh(targetIDs: Set(enabledTargets.map(\.id)))
    }

    public func refresh(targetIDs: Set<UUID>) async {
        resolvedAWSCLI = cliResolver(settings.awsCLIPath)
        let targets = settings.targets.filter { targetIDs.contains($0.id) && $0.enabled }
        guard !targets.isEmpty else { return }

        guard let cliPath = resolvedAWSCLI else {
            let errorMessage = AWSError.cliNotFound(settings.awsCLIPath).localizedDescription
            let now = Date()
            for target in targets {
                var rt = runtime(for: target)
                rt.state = .unknown
                rt.reachable = false
                rt.lastError = errorMessage
                rt.lastChecked = now
                runtimeByID[target.id] = rt
            }
            return
        }

        nextGeneration &+= 1
        let gen = nextGeneration
        for target in targets {
            generationByID[target.id] = gen
        }

        isRefreshing = true
        defer { isRefreshing = false }

        struct GroupKey: Hashable, Sendable {
            let profile: String?
            let region: String?
        }

        let grouped = Dictionary(grouping: targets) { GroupKey(profile: $0.normalizedProfile, region: $0.normalizedRegion) }
        let service = ec2Service

        struct GroupResult: Sendable {
            let targets: [EC2Target]
            let snapshots: [String: InstanceSnapshot]?
            let errorMessage: String?
        }

        let groupResults: [GroupResult] = await withTaskGroup(of: GroupResult.self) { group in
            for (key, groupTargets) in grouped {
                let ids = Array(Set(groupTargets.map(\.instanceID)))
                group.addTask {
                    do {
                        let snaps = try await service.describeInstances(
                            instanceIDs: ids,
                            profile: key.profile,
                            region: key.region,
                            cliPath: cliPath
                        )
                        return GroupResult(targets: groupTargets, snapshots: snaps, errorMessage: nil)
                    } catch is CancellationError {
                        return GroupResult(targets: groupTargets, snapshots: nil, errorMessage: nil)
                    } catch {
                        return GroupResult(targets: groupTargets, snapshots: nil, errorMessage: error.localizedDescription)
                    }
                }
            }

            var results: [GroupResult] = []
            for await result in group {
                results.append(result)
            }
            return results
        }

        var sshChecks: [(EC2Target, String)] = []
        var priceLookups: [(EC2Target, InstanceSnapshot, String, String)] = []
        let now = Date()

        for groupResult in groupResults {
            for target in groupResult.targets {
                guard generationByID[target.id] == gen else { continue }
                var rt = runtime(for: target)

                if let snaps = groupResult.snapshots {
                    if let snap = snaps[target.instanceID] {
                        rt.state = snap.state
                        rt.instanceType = snap.instanceType
                        rt.availabilityZone = snap.availabilityZone
                        rt.launchTime = snap.launchTime
                        rt.publicIP = snap.publicIP
                        rt.privateIP = snap.privateIP
                        rt.lastError = nil
                        if snap.state != .running {
                            rt.reachable = false
                        } else if target.checkSSHReachability,
                                  let host = target.resolvedSSHHost(publicIP: snap.publicIP, privateIP: snap.privateIP) {
                            sshChecks.append((target, host))
                        } else {
                            rt.reachable = false
                        }
                        if let type = snap.instanceType,
                           let region = snap.derivedRegion ?? target.normalizedRegion {
                            priceLookups.append((target, snap, type, region))
                        }
                    } else {
                        rt.state = .unknown
                        rt.reachable = false
                        rt.lastError = "인스턴스를 찾을 수 없습니다: \(target.instanceID)"
                    }
                    rt.lastChecked = now
                    runtimeByID[target.id] = rt
                } else if let errorMessage = groupResult.errorMessage {
                    rt.state = .unknown
                    rt.reachable = false
                    rt.lastError = errorMessage
                    rt.lastChecked = now
                    runtimeByID[target.id] = rt
                }
            }
        }

        if !priceLookups.isEmpty {
            let pricingProvider = pricing
            let estimates: [(UUID, CostEstimate?)] = await withTaskGroup(of: (UUID, CostEstimate?).self) { group in
                for (target, snap, instanceType, region) in priceLookups {
                    let profile = target.normalizedProfile
                    let targetID = target.id
                    group.addTask {
                        let quote = await pricingProvider.hourlyPrice(
                            instanceType: instanceType,
                            region: region,
                            profile: profile,
                            cliPath: cliPath,
                            allowNetworkLookup: true
                        )
                        let est = quote.map { CostEstimate.make(snapshot: snap, quote: $0, now: now) }
                        return (targetID, est)
                    }
                }
                var out: [(UUID, CostEstimate?)] = []
                for await pair in group { out.append(pair) }
                return out
            }
            for (id, est) in estimates {
                guard generationByID[id] == gen, var rt = runtimeByID[id] else { continue }
                rt.costEstimate = est
                runtimeByID[id] = rt
            }
        }

        if !sshChecks.isEmpty {
            let checker = reachability
            let reachabilityResults: [(UUID, Bool)] = await withTaskGroup(of: (UUID, Bool).self) { group in
                for (target, host) in sshChecks {
                    let port = target.sshPort
                    let id = target.id
                    group.addTask {
                        let ok = await checker.isTCPReachable(host: host, port: port, timeout: 3)
                        return (id, ok)
                    }
                }
                var out: [(UUID, Bool)] = []
                for await pair in group {
                    out.append(pair)
                }
                return out
            }

            let checkedAt = Date()
            for (id, ok) in reachabilityResults {
                guard generationByID[id] == gen, var rt = runtimeByID[id] else { continue }
                rt.reachable = rt.state == .running ? ok : false
                rt.lastChecked = checkedAt
                runtimeByID[id] = rt
            }
        }
    }

    public func start(targetID: UUID) async {
        await perform(targetID: targetID) { service, target, cliPath in
            try await service.startInstance(
                instanceID: target.instanceID,
                profile: target.normalizedProfile,
                region: target.normalizedRegion,
                cliPath: cliPath
            )
        }
    }

    public func stop(targetID: UUID) async {
        await perform(targetID: targetID) { service, target, cliPath in
            try await service.stopInstance(
                instanceID: target.instanceID,
                profile: target.normalizedProfile,
                region: target.normalizedRegion,
                cliPath: cliPath
            )
        }
    }

    private func perform(
        targetID: UUID,
        action: @Sendable (any EC2Service, EC2Target, String) async throws -> Void
    ) async {
        guard let target = settings.targets.first(where: { $0.id == targetID }) else { return }
        resolvedAWSCLI = cliResolver(settings.awsCLIPath)
        guard let cliPath = resolvedAWSCLI else {
            var rt = runtime(for: target)
            rt.lastError = AWSError.cliNotFound(settings.awsCLIPath).localizedDescription
            runtimeByID[target.id] = rt
            return
        }

        var rt = runtime(for: target)
        guard !rt.busy else { return }
        rt.busy = true
        runtimeByID[target.id] = rt

        do {
            try await action(ec2Service, target, cliPath)
        } catch {
            var updated = runtime(for: target)
            updated.lastError = error.localizedDescription
            runtimeByID[target.id] = updated
        }

        var afterAction = runtime(for: target)
        afterAction.busy = false
        runtimeByID[target.id] = afterAction

        await refresh(targetIDs: [target.id])
        startLoop(immediate: false)
    }

    // MARK: - On-Demand Cost Explorer (Never polled automatically)

    public var configuredProfiles: [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for target in enabledTargets {
            let p = target.normalizedProfile ?? "default"
            if seen.insert(p).inserted {
                ordered.append(p)
            }
        }
        return ordered.isEmpty ? ["default"] : ordered
    }

    public func fetchActualCost(
        profile: String?,
        period: CostPeriod = .mtd,
        forceRefresh: Bool = false
    ) async {
        resolvedAWSCLI = cliResolver(settings.awsCLIPath)
        guard let cliPath = resolvedAWSCLI else {
            lastCostError = AWSError.cliNotFound(settings.awsCLIPath).localizedDescription
            return
        }

        isLoadingCost = true
        lastCostError = nil
        defer { isLoadingCost = false }

        let lookupProfile = (profile == nil || profile == "default" || profile?.isEmpty == true) ? nil : profile
        let key = lookupProfile ?? "default"

        do {
            let report = try await costExplorer.fetchCost(
                profile: lookupProfile,
                period: period,
                groupBy: .service,
                cliPath: cliPath,
                forceRefresh: forceRefresh
            )
            costReportByProfile[key] = report
        } catch {
            lastCostError = error.localizedDescription
        }
    }

    // MARK: - AWS Discovery

    public func listAWSInstances(profile: String?, region: String?) async throws -> [InstanceSnapshot] {
        resolvedAWSCLI = cliResolver(settings.awsCLIPath)
        guard let cliPath = resolvedAWSCLI else {
            throw AWSError.cliNotFound(settings.awsCLIPath)
        }
        return try await ec2Service.listInstances(
            profile: profile?.isEmpty == true ? nil : profile,
            region: region?.isEmpty == true ? nil : region,
            cliPath: cliPath
        )
    }

    // MARK: - Target & Settings CRUD

    public func addTarget(_ target: EC2Target) {
        settings.targets.append(target)
        persistSettings()
        if target.enabled {
            startLoop(immediate: true)
        }
    }

    public func importTargets(_ newTargets: [EC2Target]) {
        guard !newTargets.isEmpty else { return }
        let existingKeys = Set(settings.targets.map { "\($0.instanceID)|\($0.normalizedProfile ?? "")|\($0.normalizedRegion ?? "")" })
        let filtered = newTargets.filter {
            !existingKeys.contains("\($0.instanceID)|\($0.normalizedProfile ?? "")|\($0.normalizedRegion ?? "")")
        }
        guard !filtered.isEmpty else { return }
        settings.targets.append(contentsOf: filtered)
        persistSettings()
        startLoop(immediate: true)
    }

    public func updateTarget(_ target: EC2Target) {
        guard let idx = settings.targets.firstIndex(where: { $0.id == target.id }) else { return }
        settings.targets[idx] = target
        persistSettings()
        if target.enabled {
            startLoop(immediate: true)
        } else {
            runtimeByID.removeValue(forKey: target.id)
            startLoop(immediate: false)
        }
    }

    public func deleteTarget(id: UUID) {
        settings.targets.removeAll { $0.id == id }
        runtimeByID.removeValue(forKey: id)
        generationByID.removeValue(forKey: id)
        persistSettings()
        startLoop(immediate: false)
    }

    public func setTargetEnabled(id: UUID, enabled: Bool) {
        guard var target = settings.targets.first(where: { $0.id == id }) else { return }
        target.enabled = enabled
        updateTarget(target)
    }

    public func updateAWSCLIPath(_ path: String) {
        settings.awsCLIPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        resolvedAWSCLI = cliResolver(settings.awsCLIPath)
        persistSettings()
        startLoop(immediate: true)
    }

    public func refreshCLIResolution() {
        resolvedAWSCLI = cliResolver(settings.awsCLIPath)
    }

    @discardableResult
    public func reloadSettingsIfChanged() -> Bool {
        let currentMtime = Self.modificationDate(of: store.fileURL)
        guard currentMtime != lastConfigModified else { return false }
        do {
            let loaded = try store.load()
            lastConfigModified = currentMtime
            lastSettingsError = nil
            guard loaded != settings else { return false }
            let validIDs = Set(loaded.targets.map(\.id))
            runtimeByID = runtimeByID.filter { validIDs.contains($0.key) }
            generationByID = generationByID.filter { validIDs.contains($0.key) }
            settings = loaded
            resolvedAWSCLI = cliResolver(settings.awsCLIPath)
            startLoop(immediate: !enabledTargets.isEmpty)
            return true
        } catch {
            lastSettingsError = error.localizedDescription
            return false
        }
    }

    private func persistSettings() {
        do {
            try store.save(settings)
            lastConfigModified = Self.modificationDate(of: store.fileURL)
            lastSettingsError = nil
        } catch {
            lastSettingsError = error.localizedDescription
        }
    }

    private static func modificationDate(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
    }
}
