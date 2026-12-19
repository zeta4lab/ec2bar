import EC2BarCore
import Foundation

public struct CLIApp: Sendable {
    public let ec2Service: any EC2Service
    public let reachability: any ReachabilityChecking
    public let sshExecutor: any SSHExecuting
    public let pricing: any PricingProviding
    public let costExplorer: any CostExploring
    public let cliResolver: @Sendable (String) -> String?
    public let profileDiscoverer: @Sendable () -> [AWSProfileInfo]
    public let io: any CLIIO
    public let pollInterval: TimeInterval
    public let sleep: @Sendable (TimeInterval) async throws -> Void
    public let now: @Sendable () -> Date

    public init(
        ec2Service: any EC2Service = AWSClient(),
        reachability: any ReachabilityChecking = TCPReachability(),
        sshExecutor: any SSHExecuting = SystemSSHExecutor(),
        pricing: any PricingProviding = PricingService(),
        costExplorer: any CostExploring = CostExplorerService(),
        cliResolver: @escaping @Sendable (String) -> String? = { AWSCLIResolver.resolve(preferredPath: $0) },
        profileDiscoverer: @escaping @Sendable () -> [AWSProfileInfo] = { AWSProfileDiscovery.discover() },
        io: any CLIIO = StandardCLIIO(),
        pollInterval: TimeInterval = 3,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.ec2Service = ec2Service
        self.reachability = reachability
        self.sshExecutor = sshExecutor
        self.pricing = pricing
        self.costExplorer = costExplorer
        self.cliResolver = cliResolver
        self.profileDiscoverer = profileDiscoverer
        self.io = io
        self.pollInterval = pollInterval
        self.sleep = sleep
        self.now = now
    }

    public func run(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> CLIExitCode {
        let wantsJSONFallback = arguments.contains("--json") || environment["EC2BAR_OUTPUT"]?.lowercased() == "json"

        let parsed: ParsedInvocation
        do {
            parsed = try CLIParser.parse(arguments: arguments, environment: environment)
        } catch let error as CLIAppError {
            emitError(error, command: arguments.first ?? "ec2bar", json: wantsJSONFallback)
            return error.exitCode
        } catch {
            let wrapped = CLIAppError(exitCode: .usageError, code: "INVALID_ARGUMENTS", message: error.localizedDescription)
            emitError(wrapped, command: arguments.first ?? "ec2bar", json: wantsJSONFallback)
            return wrapped.exitCode
        }

        let json = parsed.options.json
        do {
            return try await dispatch(parsed)
        } catch let error as CLIAppError {
            emitError(error, command: parsed.command.name, json: json)
            return error.exitCode
        } catch let error as TargetResolutionError {
            let wrapped = CLIAppError(
                exitCode: .targetNotFound,
                code: "TARGET_NOT_FOUND",
                message: error.localizedDescription,
                retryable: false,
                hint: "Run 'ec2bar list --json' to see configured targets."
            )
            emitError(wrapped, command: parsed.command.name, json: json)
            return wrapped.exitCode
        } catch let error as WaitError {
            let mapped = mapWaitError(error)
            emitError(mapped, command: parsed.command.name, json: json)
            return mapped.exitCode
        } catch let error as AWSError {
            let mapped = mapAWSError(error)
            emitError(mapped, command: parsed.command.name, json: json)
            return mapped.exitCode
        } catch {
            let wrapped = CLIAppError(
                exitCode: .runtimeError,
                code: "RUNTIME_ERROR",
                message: error.localizedDescription,
                retryable: false
            )
            emitError(wrapped, command: parsed.command.name, json: json)
            return wrapped.exitCode
        }
    }

    // MARK: - Dispatch

    private func dispatch(_ parsed: ParsedInvocation) async throws -> CLIExitCode {
        let options = parsed.options
        let store = makeStore(options: options)

        switch parsed.command {
        case .help(let topic):
            io.writeStdout(HelpText.text(for: topic))
            return .ok

        case .version:
            if options.json {
                emitSuccess(command: "version", data: VersionOutput(version: CLIVersion.current, schemaVersion: CLIVersion.schemaVersion))
            } else {
                io.writeStdout("ec2bar \(CLIVersion.current)\n")
            }
            return .ok

        case .about:
            let settings = (try? store.load()) ?? AppSettings()
            let preferredCLI = options.awsCLIPath ?? settings.awsCLIPath
            let resolvedCLI = cliResolver(preferredCLI)
            let appSupportDir = store.fileURL.deletingLastPathComponent()
            let out = AboutOutput(
                name: AppMetadata.name,
                version: AppMetadata.version,
                schemaVersion: CLIVersion.schemaVersion,
                summary: AppMetadata.summary,
                author: AppMetadata.author,
                organization: AppMetadata.organization,
                website: AppMetadata.websiteURL,
                repository: AppMetadata.repositoryURL,
                license: AppMetadata.license,
                copyright: AppMetadata.copyright,
                awsCLIPath: resolvedCLI,
                configPath: store.fileURL.path,
                pricingCachePath: appSupportDir.appendingPathComponent("pricing-cache.json").path,
                costCachePath: appSupportDir.appendingPathComponent("cost-cache.json").path
            )
            if options.json {
                emitSuccess(command: "about", data: out)
            } else {
                io.writeStdout("""
                \(out.name) \(out.version)
                \(out.summary)

                Author       : \(out.author) (\(out.organization))
                Website      : \(out.website)
                Repository   : \(out.repository)
                License      : \(out.license)
                AWS CLI      : \(out.awsCLIPath ?? "not found")
                Config       : \(out.configPath)
                Pricing Cache: \(out.pricingCachePath)
                Cost Cache   : \(out.costCachePath)
                """ + "\n")
            }
            return .ok

        case .describe:
            let manifest = DescribeOutput.current()
            if options.json {
                emitSuccess(command: "describe", data: manifest)
            } else {
                io.writeStdout(HelpText.text(for: nil))
            }
            return .ok

        case .doctor:
            return try runDoctor(store: store, options: options)

        case .list(let includeDisabled):
            let settings = try loadSettings(store: store)
            let targets = includeDisabled ? settings.targets : settings.targets.filter(\.enabled)
            if options.json {
                emitSuccess(command: "list", data: ListOutput(configPath: store.fileURL.path, targets: targets))
            } else if targets.isEmpty {
                io.writeStdout("No targets configured. Run 'ec2bar config import --all' or 'ec2bar config add ...'.\n")
            } else {
                for target in targets {
                    let statusTag = target.enabled ? "enabled" : "disabled"
                    let profile = target.normalizedProfile ?? "default"
                    let region = target.normalizedRegion ?? "-"
                    io.writeStdout("\(target.displayName)\t\(target.instanceID)\tprofile:\(profile)\tregion:\(region)\t\(target.sshHostMode.rawValue)\t\(statusTag)\n")
                }
            }
            return .ok

        case .status(let targetQuery, let includeDisabled, let checkReachability):
            return try await runStatus(
                store: store,
                options: options,
                targetQuery: targetQuery,
                includeDisabled: includeDisabled,
                checkReachability: checkReachability
            )

        case .start(let targetQuery, let wait, let timeout, let waitForSSH, let dryRun):
            return try await runStart(
                store: store,
                options: options,
                targetQuery: targetQuery,
                wait: wait,
                timeout: timeout,
                waitForSSH: waitForSSH,
                dryRun: dryRun
            )

        case .stop(let targetQuery, let yes, let wait, let timeout, let dryRun):
            return try await runStop(
                store: store,
                options: options,
                targetQuery: targetQuery,
                yes: yes,
                wait: wait,
                timeout: timeout,
                dryRun: dryRun
            )

        case .wait(let targetQuery, let goal, let timeout):
            return try await runWait(store: store, options: options, targetQuery: targetQuery, goal: goal, timeout: timeout)

        case .sshCmd(let targetQuery):
            return try await runSSHCmd(store: store, options: options, targetQuery: targetQuery)

        case .exec(let targetQuery, let ensureRunning, let waitTimeout, let execTimeout, let remoteCommand):
            return try await runExec(
                store: store,
                options: options,
                targetQuery: targetQuery,
                ensureRunning: ensureRunning,
                waitTimeout: waitTimeout,
                execTimeout: execTimeout,
                remoteCommand: remoteCommand
            )

        case .estimate(let targetQuery, let includeDisabled, let allowPricingAPI):
            return try await runEstimate(
                store: store,
                options: options,
                targetQuery: targetQuery,
                includeDisabled: includeDisabled,
                allowPricingAPI: allowPricingAPI
            )

        case .cost(let profile, let period, let groupBy, let forceRefresh):
            return try await runCost(
                store: store,
                options: options,
                profile: profile,
                period: period,
                groupBy: groupBy,
                forceRefresh: forceRefresh
            )

        case .profiles:
            let profiles = profileDiscoverer()
            if options.json {
                emitSuccess(command: "profiles", data: ProfilesOutput(profiles: profiles))
            } else if profiles.isEmpty {
                io.writeStdout("No AWS profiles found in ~/.aws/config or ~/.aws/credentials.\n")
            } else {
                for p in profiles {
                    io.writeStdout("\(p.name)\t\(p.region ?? "-")\n")
                }
            }
            return .ok

        case .discover(let profile, let region):
            let settings = try loadSettings(store: store)
            let cliPath = try resolveAWSCLI(settings: settings, options: options)
            let instances = try await ec2Service.listInstances(profile: profile, region: region, cliPath: cliPath)
            if options.json {
                emitSuccess(command: "discover", data: DiscoverOutput(profile: profile ?? "default", region: region, instances: instances))
            } else if instances.isEmpty {
                io.writeStdout("No EC2 instances found.\n")
            } else {
                for inst in instances {
                    let name = inst.name ?? "-"
                    let ip = inst.publicIP ?? inst.privateIP ?? "-"
                    io.writeStdout("\(name)\t\(inst.instanceID)\t\(inst.state.rawValue)\t\(inst.instanceType ?? "-")\t\(ip)\n")
                }
            }
            return .ok

        case .configShow:
            let settings = try loadSettings(store: store)
            if options.json {
                emitSuccess(command: "config.show", data: ConfigShowOutput(configPath: store.fileURL.path, settings: settings))
            } else {
                io.writeStdout("Config: \(store.fileURL.path)\n")
                io.writeStdout("AWS CLI: \(settings.awsCLIPath.isEmpty ? "(auto)" : settings.awsCLIPath)\n")
                io.writeStdout("Targets: \(settings.targets.count)\n")
                for t in settings.targets {
                    io.writeStdout("  - \(t.displayName) (\(t.instanceID)) profile=\(t.normalizedProfile ?? "default") host=\(t.previewSSHCommand())\n")
                }
            }
            return .ok

        case .configAdd(let name, let instanceID, let profile, let region, let hostMode, let host, let user, let port, let checkReachability, let enabled):
            var settings = try loadSettings(store: store)
            let target = EC2Target(
                name: name.isEmpty ? instanceID : name,
                instanceID: instanceID,
                awsProfile: profile,
                region: region,
                sshHostMode: hostMode,
                sshHost: host,
                sshUser: user,
                sshPort: port,
                checkSSHReachability: checkReachability,
                enabled: enabled
            )
            settings.targets.append(target)
            try saveSettings(settings, store: store)
            if options.json {
                emitSuccess(command: "config.add", data: ConfigMutationOutput(configPath: store.fileURL.path, added: [target], removed: []))
            } else {
                io.writeStdout("Added \(target.displayName) (\(target.instanceID))\n")
            }
            return .ok

        case .configRemove(let targetQuery):
            var settings = try loadSettings(store: store)
            let target = try TargetResolver.resolve(query: targetQuery, in: settings.targets)
            settings.targets.removeAll { $0.id == target.id }
            try saveSettings(settings, store: store)
            if options.json {
                emitSuccess(command: "config.remove", data: ConfigMutationOutput(configPath: store.fileURL.path, added: [], removed: [target]))
            } else {
                io.writeStdout("Removed \(target.displayName) (\(target.instanceID))\n")
            }
            return .ok

        case .configImport(let profile, let region, let instanceIDs, let importAll, let hostMode, let user):
            var settings = try loadSettings(store: store)
            let cliPath = try resolveAWSCLI(settings: settings, options: options)
            let discovered = try await ec2Service.listInstances(profile: profile, region: region, cliPath: cliPath)
            let idFilter = Set(instanceIDs)
            let selected = importAll ? discovered : discovered.filter { idFilter.contains($0.instanceID) }

            let existingKeys = Set(settings.targets.map { "\($0.instanceID)|\($0.normalizedProfile ?? "")|\($0.normalizedRegion ?? "")" })
            var added: [EC2Target] = []
            for snap in selected {
                let normProfile = profile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let normRegion = region?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let key = "\(snap.instanceID)|\(normProfile)|\(normRegion)"
                guard !existingKeys.contains(key) else { continue }
                let manualHost = snap.name ?? snap.publicIP ?? snap.privateIP ?? ""
                let target = EC2Target(
                    name: snap.name ?? snap.instanceID,
                    instanceID: snap.instanceID,
                    awsProfile: normProfile,
                    region: normRegion,
                    sshHostMode: hostMode,
                    sshHost: hostMode == .manual ? manualHost : "",
                    sshUser: user,
                    sshPort: 22,
                    checkSSHReachability: true,
                    enabled: true
                )
                settings.targets.append(target)
                added.append(target)
            }
            if !added.isEmpty {
                try saveSettings(settings, store: store)
            }
            if options.json {
                emitSuccess(command: "config.import", data: ConfigMutationOutput(configPath: store.fileURL.path, added: added, removed: []))
            } else {
                io.writeStdout("Imported \(added.count) target(s).\n")
                for t in added {
                    io.writeStdout("  + \(t.displayName) (\(t.instanceID))\n")
                }
            }
            return .ok
        }
    }

    // MARK: - Subcommand Implementations

    private func runDoctor(store: ConfigStore, options: GlobalOptions) throws -> CLIExitCode {
        let configExists = FileManager.default.fileExists(atPath: store.fileURL.path)
        var configValid = true
        var configError: String?
        var loadedSettings = AppSettings()
        do {
            loadedSettings = try store.load()
        } catch {
            configValid = false
            configError = error.localizedDescription
        }

        let configuredCLI = options.awsCLIPath ?? loadedSettings.awsCLIPath
        let resolvedCLI = cliResolver(configuredCLI)
        let profiles = profileDiscoverer()
        let healthy = (resolvedCLI != nil) && configValid

        let output = DoctorOutput(
            healthy: healthy,
            version: CLIVersion.current,
            awsCLIPath: resolvedCLI,
            configuredAWSCLIPath: configuredCLI.isEmpty ? nil : configuredCLI,
            configPath: store.fileURL.path,
            configExists: configExists,
            configValid: configValid,
            configError: configError,
            profilesCount: profiles.count,
            targetsCount: loadedSettings.targets.count,
            enabledTargetsCount: loadedSettings.targets.filter(\.enabled).count
        )

        if options.json {
            emitSuccess(command: "doctor", data: output)
        } else {
            io.writeStdout("ec2bar \(output.version)\n")
            io.writeStdout("  aws CLI : \(output.awsCLIPath ?? "NOT FOUND")\n")
            io.writeStdout("  config  : \(output.configPath) (\(output.configValid ? (output.configExists ? "ok" : "not created yet") : "invalid: \(output.configError ?? "")"))\n")
            io.writeStdout("  profiles: \(output.profilesCount)\n")
            io.writeStdout("  targets : \(output.enabledTargetsCount) enabled / \(output.targetsCount) total\n")
        }

        return healthy ? .ok : (resolvedCLI == nil ? .prerequisiteMissing : .runtimeError)
    }

    private func runStatus(
        store: ConfigStore,
        options: GlobalOptions,
        targetQuery: String?,
        includeDisabled: Bool,
        checkReachability: Bool
    ) async throws -> CLIExitCode {
        let settings = try loadSettings(store: store)
        let cliPath = try resolveAWSCLI(settings: settings, options: options)

        let targets: [EC2Target]
        if let targetQuery {
            targets = [try TargetResolver.resolve(query: targetQuery, in: settings.targets)]
        } else {
            targets = includeDisabled ? settings.targets : settings.targets.filter(\.enabled)
        }

        guard !targets.isEmpty else {
            if options.json {
                emitSuccess(command: "status", data: StatusOutput(items: []))
            } else {
                io.writeStdout("No enabled targets configured.\n")
            }
            return .ok
        }

        struct GroupKey: Hashable, Sendable {
            let profile: String?
            let region: String?
        }

        let grouped = Dictionary(grouping: targets) { GroupKey(profile: $0.normalizedProfile, region: $0.normalizedRegion) }
        let service = ec2Service

        struct GroupFetch: Sendable {
            let targets: [EC2Target]
            let snapshots: [String: InstanceSnapshot]?
            let error: String?
        }

        let fetches: [GroupFetch] = await withTaskGroup(of: GroupFetch.self) { group in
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
                        return GroupFetch(targets: groupTargets, snapshots: snaps, error: nil)
                    } catch {
                        return GroupFetch(targets: groupTargets, snapshots: nil, error: error.localizedDescription)
                    }
                }
            }
            var out: [GroupFetch] = []
            for await item in group { out.append(item) }
            return out
        }

        var snapshotByTargetID: [UUID: InstanceSnapshot] = [:]
        var errorByTargetID: [UUID: String] = [:]
        var sshProbes: [(UUID, String, UInt16)] = []

        for fetch in fetches {
            for target in fetch.targets {
                if let snaps = fetch.snapshots {
                    if let snap = snaps[target.instanceID] {
                        snapshotByTargetID[target.id] = snap
                        if checkReachability, target.checkSSHReachability, snap.state == .running,
                           let host = target.resolvedSSHHost(publicIP: snap.publicIP, privateIP: snap.privateIP) {
                            sshProbes.append((target.id, host, target.sshPort))
                        }
                    } else {
                        errorByTargetID[target.id] = "Instance not found in AWS: \(target.instanceID)"
                    }
                } else if let err = fetch.error {
                    errorByTargetID[target.id] = err
                }
            }
        }

        var reachableByID: [UUID: Bool] = [:]
        if !sshProbes.isEmpty {
            let checker = reachability
            let pairs: [(UUID, Bool)] = await withTaskGroup(of: (UUID, Bool).self) { group in
                for (id, host, port) in sshProbes {
                    group.addTask {
                        let ok = await checker.isTCPReachable(host: host, port: port, timeout: 3)
                        return (id, ok)
                    }
                }
                var out: [(UUID, Bool)] = []
                for await pair in group { out.append(pair) }
                return out
            }
            for (id, ok) in pairs {
                reachableByID[id] = ok
            }
        }

        let estimateByID = await resolveEstimates(
            targets: targets,
            snapshotByTargetID: snapshotByTargetID,
            cliPath: cliPath,
            allowPricingAPI: true
        )

        let items: [TargetStatusItem] = targets.map { target in
            let snap = snapshotByTargetID[target.id]
            let err = errorByTargetID[target.id]
            let state = snap?.state ?? .unknown
            let host = target.resolvedSSHHost(publicIP: snap?.publicIP, privateIP: snap?.privateIP)
            let reachable = (state == .running) ? (reachableByID[target.id] ?? false) : false
            let shouldCheck = checkReachability && target.checkSSHReachability
            let ready = (state == .running) && (shouldCheck ? (host != nil && reachable) : true)

            return TargetStatusItem(
                name: target.displayName,
                instanceID: target.instanceID,
                profile: target.normalizedProfile ?? "default",
                region: snap?.derivedRegion ?? target.normalizedRegion,
                instanceType: snap?.instanceType,
                launchTime: snap?.launchTime.map(formatISO8601),
                enabled: target.enabled,
                state: state,
                reachable: reachable,
                ready: ready,
                publicIP: snap?.publicIP,
                privateIP: snap?.privateIP,
                sshHost: host,
                sshCommand: host.map { target.sshCommand(resolvedHost: $0) },
                estimate: estimateByID[target.id],
                error: err
            )
        }

        let anyError = items.contains { $0.error != nil }
        if options.json {
            emitSuccess(command: "status", data: StatusOutput(items: items))
        } else {
            for item in items {
                let sym = statusSymbol(state: item.state, ready: item.ready, hasError: item.error != nil)
                let sshPart = item.ready ? "ssh:ready" : (item.state == .running ? "ssh:waiting" : "ssh:-")
                let hostPart = item.sshHost ?? "-"
                let estPart: String
                if let est = item.estimate {
                    if let uptime = est.formattedUptime, let sess = est.formattedSessionCost {
                        estPart = "\t\(uptime) (\(sess), \(est.formattedHourlyRate))"
                    } else {
                        estPart = "\t\(est.formattedHourlyRate)"
                    }
                } else {
                    estPart = ""
                }
                let errPart = item.error.map { "\terror:\($0)" } ?? ""
                io.writeStdout("\(sym) \(item.name)\t\(item.instanceID)\t\(item.state.rawValue)\t\(sshPart)\t\(hostPart)\(estPart)\(errPart)\n")
            }
        }
        return anyError ? .runtimeError : .ok
    }

    private func runEstimate(
        store: ConfigStore,
        options: GlobalOptions,
        targetQuery: String?,
        includeDisabled: Bool,
        allowPricingAPI: Bool
    ) async throws -> CLIExitCode {
        let settings = try loadSettings(store: store)
        let cliPath = try resolveAWSCLI(settings: settings, options: options)

        let targets: [EC2Target]
        if let targetQuery {
            targets = [try TargetResolver.resolve(query: targetQuery, in: settings.targets)]
        } else {
            targets = includeDisabled ? settings.targets : settings.targets.filter(\.enabled)
        }

        guard !targets.isEmpty else {
            let empty = EstimateOutput(
                items: [],
                runningHourlyBurnRateUSD: 0,
                runningSessionTotalUSD: 0,
                monthly24x7TotalUSD: 0,
                monthlyWorkday8hTotalUSD: 0
            )
            if options.json {
                emitSuccess(command: "estimate", data: empty)
            } else {
                io.writeStdout("No enabled targets configured.\n")
            }
            return .ok
        }

        struct GroupKey: Hashable, Sendable {
            let profile: String?
            let region: String?
        }

        let grouped = Dictionary(grouping: targets) { GroupKey(profile: $0.normalizedProfile, region: $0.normalizedRegion) }
        let service = ec2Service

        struct GroupFetch: Sendable {
            let targets: [EC2Target]
            let snapshots: [String: InstanceSnapshot]?
            let error: String?
        }

        let fetches: [GroupFetch] = await withTaskGroup(of: GroupFetch.self) { group in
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
                        return GroupFetch(targets: groupTargets, snapshots: snaps, error: nil)
                    } catch {
                        return GroupFetch(targets: groupTargets, snapshots: nil, error: error.localizedDescription)
                    }
                }
            }
            var out: [GroupFetch] = []
            for await item in group { out.append(item) }
            return out
        }

        var snapshotByTargetID: [UUID: InstanceSnapshot] = [:]
        var errorByTargetID: [UUID: String] = [:]
        for fetch in fetches {
            for target in fetch.targets {
                if let snaps = fetch.snapshots {
                    if let snap = snaps[target.instanceID] {
                        snapshotByTargetID[target.id] = snap
                    } else {
                        errorByTargetID[target.id] = "Instance not found in AWS: \(target.instanceID)"
                    }
                } else if let err = fetch.error {
                    errorByTargetID[target.id] = err
                }
            }
        }

        let estimateByID = await resolveEstimates(
            targets: targets,
            snapshotByTargetID: snapshotByTargetID,
            cliPath: cliPath,
            allowPricingAPI: allowPricingAPI
        )

        var runningBurn: Double = 0
        var runningSession: Double = 0
        var monthly24x7: Double = 0
        var monthlyWorkday: Double = 0

        let items: [TargetEstimateItem] = targets.map { target in
            let snap = snapshotByTargetID[target.id]
            let est = estimateByID[target.id]
            let state = snap?.state ?? .unknown
            if let est {
                if state == .running {
                    runningBurn += est.hourlyRateUSD
                    runningSession += est.sessionEstimatedUSD ?? 0
                }
                monthly24x7 += est.monthly24x7USD
                monthlyWorkday += est.monthlyWorkday8hUSD
            }
            return TargetEstimateItem(
                name: target.displayName,
                instanceID: target.instanceID,
                profile: target.normalizedProfile ?? "default",
                region: snap?.derivedRegion ?? target.normalizedRegion,
                state: state,
                instanceType: snap?.instanceType,
                launchTime: snap?.launchTime.map(formatISO8601),
                estimate: est,
                error: errorByTargetID[target.id]
            )
        }

        let out = EstimateOutput(
            items: items,
            runningHourlyBurnRateUSD: round4(runningBurn),
            runningSessionTotalUSD: round4(runningSession),
            monthly24x7TotalUSD: round2(monthly24x7),
            monthlyWorkday8hTotalUSD: round2(monthlyWorkday)
        )

        let anyError = items.contains { $0.error != nil }
        if options.json {
            emitSuccess(command: "estimate", data: out)
        } else {
            for item in items {
                if let est = item.estimate {
                    let sessionPart = est.formattedUptime.map { "\($0) · \(est.formattedSessionCost ?? "-")" } ?? "-"
                    io.writeStdout("\(item.name)\t\(item.state.rawValue)\t\(est.instanceType)\t\(est.formattedHourlyRate)\tsession:\(sessionPart)\t24x7:~$\(String(format: "%.2f", est.monthly24x7USD))/mo\t[\(est.rateSource.rawValue)]\n")
                } else {
                    io.writeStdout("\(item.name)\t\(item.state.rawValue)\t\(item.instanceType ?? "-")\tno-price\(item.error.map { "\terror:\($0)" } ?? "")\n")
                }
            }
            io.writeStdout(String(
                format: "Total: running $%.4f/hr (session ~$%.4f) · 24x7 ~$%.2f/mo · 8h/day ~$%.2f/mo\n",
                out.runningHourlyBurnRateUSD,
                out.runningSessionTotalUSD,
                out.monthly24x7TotalUSD,
                out.monthlyWorkday8hTotalUSD
            ))
        }
        return anyError ? .runtimeError : .ok
    }

    private func runCost(
        store: ConfigStore,
        options: GlobalOptions,
        profile: String?,
        period: CostPeriod,
        groupBy: CostGroupBy,
        forceRefresh: Bool
    ) async throws -> CLIExitCode {
        let settings = try loadSettings(store: store)
        let cliPath = try resolveAWSCLI(settings: settings, options: options)

        let effectiveProfile: String?
        if let profile, !profile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            effectiveProfile = profile == "default" ? nil : profile
        } else {
            let enabledProfiles = Set(settings.targets.filter(\.enabled).map { $0.normalizedProfile ?? "default" })
            if enabledProfiles.count == 1, let only = enabledProfiles.first {
                effectiveProfile = (only == "default") ? nil : only
            } else {
                effectiveProfile = nil
            }
        }

        let report: CostReport
        do {
            report = try await costExplorer.fetchCost(
                profile: effectiveProfile,
                period: period,
                groupBy: groupBy,
                cliPath: cliPath,
                forceRefresh: forceRefresh
            )
        } catch let error as AWSError {
            let hint: String?
            if case .commandFailed(_, let msg) = error,
               msg.localizedCaseInsensitiveContains("AccessDenied") || msg.localizedCaseInsensitiveContains("not authorized") {
                hint = "Grant 'ce:GetCostAndUsage' IAM permission on this profile, or use free 'ec2bar estimate --json'."
            } else {
                hint = "Ensure Cost Explorer is enabled in AWS Billing, or use free 'ec2bar estimate --json'."
            }
            throw CLIAppError(
                exitCode: .runtimeError,
                code: "COST_EXPLORER_ERROR",
                message: error.localizedDescription,
                retryable: false,
                hint: hint
            )
        }

        if options.json {
            emitSuccess(command: "cost", data: report)
        } else {
            let tag = report.cached ? "cached" : "live"
            io.writeStdout("AWS Cost (\(report.profile)) · \(report.period.rawValue) [\(report.startDate) ..< \(report.endDate)] (\(tag))\n")
            io.writeStdout(String(format: "Total: $%.2f %@\n", report.totalUSD, report.currency))
            for item in report.breakdown {
                io.writeStdout(String(format: "  - %@: $%.4f\n", item.key, item.amountUSD))
            }
        }
        return .ok
    }

    private func resolveEstimates(
        targets: [EC2Target],
        snapshotByTargetID: [UUID: InstanceSnapshot],
        cliPath: String,
        allowPricingAPI: Bool
    ) async -> [UUID: CostEstimate] {
        let pricingProvider = pricing
        let currentNow = now()
        let pairs: [(UUID, CostEstimate?)] = await withTaskGroup(of: (UUID, CostEstimate?).self) { group in
            for target in targets {
                guard let snap = snapshotByTargetID[target.id],
                      let instanceType = snap.instanceType,
                      let region = snap.derivedRegion ?? target.normalizedRegion else {
                    continue
                }
                let profile = target.normalizedProfile
                let targetID = target.id
                group.addTask {
                    let quote = await pricingProvider.hourlyPrice(
                        instanceType: instanceType,
                        region: region,
                        profile: profile,
                        cliPath: cliPath,
                        allowNetworkLookup: allowPricingAPI
                    )
                    return (targetID, quote.map { CostEstimate.make(snapshot: snap, quote: $0, now: currentNow) })
                }
            }
            var out: [(UUID, CostEstimate?)] = []
            for await pair in group { out.append(pair) }
            return out
        }

        var result: [UUID: CostEstimate] = [:]
        for (id, est) in pairs {
            if let est { result[id] = est }
        }
        return result
    }

    private func formatISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private func round4(_ value: Double) -> Double {
        (value * 10000).rounded() / 10000
    }

    private func round2(_ value: Double) -> Double {
        (value * 100).rounded() / 100
    }

    private func runStart(
        store: ConfigStore,
        options: GlobalOptions,
        targetQuery: String,
        wait: Bool,
        timeout: TimeInterval,
        waitForSSH: Bool,
        dryRun: Bool
    ) async throws -> CLIExitCode {
        let settings = try loadSettings(store: store)
        let cliPath = try resolveAWSCLI(settings: settings, options: options)
        let target = try TargetResolver.resolve(query: targetQuery, in: settings.targets)
        let startedAt = now()

        let current = try await fetchSnapshot(for: target, cliPath: cliPath)
        if current.state == .stopping || current.state == .shuttingDown {
            throw CLIAppError(
                exitCode: .runtimeError,
                code: "STATE_CONFLICT",
                message: "Target '\(target.displayName)' is currently '\(current.state.rawValue)' and cannot be started yet.",
                retryable: true,
                hint: "Wait for it to finish stopping ('ec2bar wait \(target.displayName) --for stopped') then retry."
            )
        }
        if current.state == .terminated {
            throw CLIAppError(
                exitCode: .runtimeError,
                code: "INSTANCE_TERMINATED",
                message: "Target '\(target.displayName)' (\(target.instanceID)) is terminated.",
                retryable: false
            )
        }

        let alreadyRunning = (current.state == .running)
        let needsStartCall = (current.state == .stopped)

        if dryRun {
            let host = target.resolvedSSHHost(publicIP: current.publicIP, privateIP: current.privateIP)
            let out = ActionOutput(
                target: target.displayName,
                instanceID: target.instanceID,
                state: current.state,
                reachable: false,
                alreadyInDesiredState: alreadyRunning,
                dryRun: true,
                publicIP: current.publicIP,
                privateIP: current.privateIP,
                sshHost: host,
                sshCommand: host.map { target.sshCommand(resolvedHost: $0) },
                elapsedSeconds: 0
            )
            emitActionOutput(command: "start", output: out, json: options.json)
            return .ok
        }

        if needsStartCall {
            try await ec2Service.startInstance(
                instanceID: target.instanceID,
                profile: target.normalizedProfile,
                region: target.normalizedRegion,
                cliPath: cliPath
            )
        }

        if wait {
            let waiter = makeWaiter()
            let goal: WaitGoal = (waitForSSH && target.checkSSHReachability) ? .ready : .running
            let result = try await waiter.wait(
                for: target,
                goal: goal,
                cliPath: cliPath,
                timeout: timeout,
                checkSSHReachability: waitForSSH && target.checkSSHReachability
            )
            let out = ActionOutput(
                target: target.displayName,
                instanceID: target.instanceID,
                state: result.snapshot.state,
                reachable: result.reachable,
                alreadyInDesiredState: alreadyRunning,
                dryRun: false,
                publicIP: result.snapshot.publicIP,
                privateIP: result.snapshot.privateIP,
                sshHost: result.resolvedSSHHost,
                sshCommand: result.resolvedSSHHost.map { target.sshCommand(resolvedHost: $0) },
                elapsedSeconds: max(0, now().timeIntervalSince(startedAt))
            )
            emitActionOutput(command: "start", output: out, json: options.json)
            return .ok
        } else {
            let latest = needsStartCall ? (try await fetchSnapshot(for: target, cliPath: cliPath)) : current
            let host = target.resolvedSSHHost(publicIP: latest.publicIP, privateIP: latest.privateIP)
            let out = ActionOutput(
                target: target.displayName,
                instanceID: target.instanceID,
                state: latest.state,
                reachable: false,
                alreadyInDesiredState: alreadyRunning,
                dryRun: false,
                publicIP: latest.publicIP,
                privateIP: latest.privateIP,
                sshHost: host,
                sshCommand: host.map { target.sshCommand(resolvedHost: $0) },
                elapsedSeconds: max(0, now().timeIntervalSince(startedAt))
            )
            emitActionOutput(command: "start", output: out, json: options.json)
            return .ok
        }
    }

    private func runStop(
        store: ConfigStore,
        options: GlobalOptions,
        targetQuery: String,
        yes: Bool,
        wait: Bool,
        timeout: TimeInterval,
        dryRun: Bool
    ) async throws -> CLIExitCode {
        if !yes && !dryRun {
            throw CLIAppError(
                exitCode: .usageError,
                code: "CONFIRMATION_REQUIRED",
                message: "Stopping an EC2 instance requires explicit confirmation.",
                retryable: false,
                hint: "Re-run with --yes (-y) to stop '\(targetQuery)', or pass --dry-run to inspect."
            )
        }

        let settings = try loadSettings(store: store)
        let cliPath = try resolveAWSCLI(settings: settings, options: options)
        let target = try TargetResolver.resolve(query: targetQuery, in: settings.targets)
        let startedAt = now()

        let current = try await fetchSnapshot(for: target, cliPath: cliPath)
        let alreadyStopped = (current.state == .stopped)

        if dryRun {
            let out = ActionOutput(
                target: target.displayName,
                instanceID: target.instanceID,
                state: current.state,
                reachable: false,
                alreadyInDesiredState: alreadyStopped,
                dryRun: true,
                publicIP: current.publicIP,
                privateIP: current.privateIP,
                sshHost: nil,
                sshCommand: nil,
                elapsedSeconds: 0
            )
            emitActionOutput(command: "stop", output: out, json: options.json)
            return .ok
        }

        let needsStopCall = (current.state == .running || current.state == .pending)
        if needsStopCall {
            try await ec2Service.stopInstance(
                instanceID: target.instanceID,
                profile: target.normalizedProfile,
                region: target.normalizedRegion,
                cliPath: cliPath
            )
        }

        if wait {
            let waiter = makeWaiter()
            let result = try await waiter.wait(for: target, goal: .stopped, cliPath: cliPath, timeout: timeout)
            let out = ActionOutput(
                target: target.displayName,
                instanceID: target.instanceID,
                state: result.snapshot.state,
                reachable: false,
                alreadyInDesiredState: alreadyStopped,
                dryRun: false,
                publicIP: result.snapshot.publicIP,
                privateIP: result.snapshot.privateIP,
                sshHost: nil,
                sshCommand: nil,
                elapsedSeconds: max(0, now().timeIntervalSince(startedAt))
            )
            emitActionOutput(command: "stop", output: out, json: options.json)
            return .ok
        } else {
            let latest = needsStopCall ? (try await fetchSnapshot(for: target, cliPath: cliPath)) : current
            let out = ActionOutput(
                target: target.displayName,
                instanceID: target.instanceID,
                state: latest.state,
                reachable: false,
                alreadyInDesiredState: alreadyStopped,
                dryRun: false,
                publicIP: latest.publicIP,
                privateIP: latest.privateIP,
                sshHost: nil,
                sshCommand: nil,
                elapsedSeconds: max(0, now().timeIntervalSince(startedAt))
            )
            emitActionOutput(command: "stop", output: out, json: options.json)
            return .ok
        }
    }

    private func runWait(
        store: ConfigStore,
        options: GlobalOptions,
        targetQuery: String,
        goal: WaitGoal,
        timeout: TimeInterval
    ) async throws -> CLIExitCode {
        let settings = try loadSettings(store: store)
        let cliPath = try resolveAWSCLI(settings: settings, options: options)
        let target = try TargetResolver.resolve(query: targetQuery, in: settings.targets)

        let result = try await makeWaiter().wait(for: target, goal: goal, cliPath: cliPath, timeout: timeout)
        let out = WaitOutput(
            target: target.displayName,
            instanceID: target.instanceID,
            goal: goal,
            state: result.snapshot.state,
            reachable: result.reachable,
            publicIP: result.snapshot.publicIP,
            privateIP: result.snapshot.privateIP,
            sshHost: result.resolvedSSHHost,
            sshCommand: result.resolvedSSHHost.map { target.sshCommand(resolvedHost: $0) },
            elapsedSeconds: result.elapsedSeconds
        )

        if options.json {
            emitSuccess(command: "wait", data: out)
        } else {
            io.writeStdout("\(out.target): \(out.state.rawValue) (goal: \(goal.rawValue), elapsed: \(String(format: "%.1fs", out.elapsedSeconds)))\n")
        }
        return .ok
    }

    private func runSSHCmd(
        store: ConfigStore,
        options: GlobalOptions,
        targetQuery: String
    ) async throws -> CLIExitCode {
        let settings = try loadSettings(store: store)
        let target = try TargetResolver.resolve(query: targetQuery, in: settings.targets)

        let host: String?
        if target.sshHostMode == .manual {
            host = target.resolvedSSHHost(publicIP: nil, privateIP: nil)
        } else {
            let cliPath = try resolveAWSCLI(settings: settings, options: options)
            let snap = try await fetchSnapshot(for: target, cliPath: cliPath)
            host = target.resolvedSSHHost(publicIP: snap.publicIP, privateIP: snap.privateIP)
        }

        guard let resolvedHost = host else {
            throw CLIAppError(
                exitCode: .runtimeError,
                code: "SSH_HOST_UNAVAILABLE",
                message: "Could not resolve SSH host for '\(target.displayName)' (mode: \(target.sshHostMode.rawValue)).",
                retryable: true,
                hint: "Ensure the instance is running and has an IP address assigned."
            )
        }

        let cmd = target.sshCommand(resolvedHost: resolvedHost)
        let args = target.sshArguments(resolvedHost: resolvedHost)
        let out = SSHCmdOutput(
            target: target.displayName,
            instanceID: target.instanceID,
            host: resolvedHost,
            port: target.sshPort,
            user: target.sshUser.isEmpty ? nil : target.sshUser,
            command: cmd,
            arguments: args
        )

        if options.json {
            emitSuccess(command: "ssh-cmd", data: out)
        } else {
            io.writeStdout("\(cmd)\n")
        }
        return .ok
    }

    private func runExec(
        store: ConfigStore,
        options: GlobalOptions,
        targetQuery: String,
        ensureRunning: Bool,
        waitTimeout: TimeInterval,
        execTimeout: TimeInterval,
        remoteCommand: [String]
    ) async throws -> CLIExitCode {
        let settings = try loadSettings(store: store)
        let target = try TargetResolver.resolve(query: targetQuery, in: settings.targets)

        var startedInstance = false
        let resolvedHost: String

        if ensureRunning {
            let cliPath = try resolveAWSCLI(settings: settings, options: options)
            let current = try await fetchSnapshot(for: target, cliPath: cliPath)
            if current.state == .stopped {
                try await ec2Service.startInstance(
                    instanceID: target.instanceID,
                    profile: target.normalizedProfile,
                    region: target.normalizedRegion,
                    cliPath: cliPath
                )
                startedInstance = true
            } else if current.state == .stopping || current.state == .shuttingDown {
                throw CLIAppError(
                    exitCode: .runtimeError,
                    code: "STATE_CONFLICT",
                    message: "Target '\(target.displayName)' is currently '\(current.state.rawValue)'.",
                    retryable: true
                )
            }
            let waitResult = try await makeWaiter().wait(for: target, goal: .ready, cliPath: cliPath, timeout: waitTimeout)
            guard let host = waitResult.resolvedSSHHost else {
                throw CLIAppError(
                    exitCode: .runtimeError,
                    code: "SSH_HOST_UNAVAILABLE",
                    message: "Instance is running but SSH host could not be resolved."
                )
            }
            resolvedHost = host
        } else if target.sshHostMode == .manual, let host = target.resolvedSSHHost(publicIP: nil, privateIP: nil) {
            resolvedHost = host
        } else {
            let cliPath = try resolveAWSCLI(settings: settings, options: options)
            let snap = try await fetchSnapshot(for: target, cliPath: cliPath)
            guard snap.state == .running else {
                throw CLIAppError(
                    exitCode: .runtimeError,
                    code: "INSTANCE_NOT_RUNNING",
                    message: "Target '\(target.displayName)' is '\(snap.state.rawValue)'.",
                    retryable: true,
                    hint: "Re-run with --ensure-running to start it automatically."
                )
            }
            guard let host = target.resolvedSSHHost(publicIP: snap.publicIP, privateIP: snap.privateIP) else {
                throw CLIAppError(
                    exitCode: .runtimeError,
                    code: "SSH_HOST_UNAVAILABLE",
                    message: "SSH host could not be resolved for '\(target.displayName)'."
                )
            }
            resolvedHost = host
        }

        let execResult = try await sshExecutor.execute(
            target: target,
            resolvedHost: resolvedHost,
            remoteCommand: remoteCommand,
            timeout: execTimeout
        )

        if options.json {
            let out = ExecOutput(
                target: target.displayName,
                instanceID: target.instanceID,
                host: resolvedHost,
                startedInstance: startedInstance,
                remoteExitCode: execResult.exitCode,
                stdout: execResult.stdout,
                stderr: execResult.stderr,
                elapsedSeconds: execResult.elapsedSeconds
            )
            emitSuccess(command: "exec", data: out)
        } else {
            if !execResult.stdout.isEmpty {
                io.writeStdout(execResult.stdout)
            }
            if !execResult.stderr.isEmpty {
                io.writeStderr(execResult.stderr)
            }
        }

        return execResult.exitCode == 0 ? .ok : .runtimeError
    }

    // MARK: - Helpers

    private func makeStore(options: GlobalOptions) -> ConfigStore {
        if let path = options.configPath {
            let expanded = (path as NSString).expandingTildeInPath
            return ConfigStore(fileURL: URL(fileURLWithPath: expanded))
        }
        return ConfigStore()
    }

    private func loadSettings(store: ConfigStore) throws -> AppSettings {
        do {
            return try store.load()
        } catch {
            throw CLIAppError(
                exitCode: .runtimeError,
                code: "CONFIG_READ_ERROR",
                message: "Failed to read config at \(store.fileURL.path): \(error.localizedDescription)"
            )
        }
    }

    private func saveSettings(_ settings: AppSettings, store: ConfigStore) throws {
        do {
            try store.save(settings)
        } catch {
            throw CLIAppError(
                exitCode: .runtimeError,
                code: "CONFIG_WRITE_ERROR",
                message: "Failed to save config at \(store.fileURL.path): \(error.localizedDescription)"
            )
        }
    }

    private func resolveAWSCLI(settings: AppSettings, options: GlobalOptions) throws -> String {
        let preferred = options.awsCLIPath ?? settings.awsCLIPath
        guard let path = cliResolver(preferred) else {
            throw CLIAppError(
                exitCode: .prerequisiteMissing,
                code: "AWS_CLI_NOT_FOUND",
                message: AWSError.cliNotFound(preferred.isEmpty ? nil : preferred).localizedDescription,
                retryable: false,
                hint: "Install AWS CLI v2 or pass --aws-cli <path>."
            )
        }
        return path
    }

    private func fetchSnapshot(for target: EC2Target, cliPath: String) async throws -> InstanceSnapshot {
        let snaps = try await ec2Service.describeInstances(
            instanceIDs: [target.instanceID],
            profile: target.normalizedProfile,
            region: target.normalizedRegion,
            cliPath: cliPath
        )
        guard let snap = snaps[target.instanceID] else {
            throw CLIAppError(
                exitCode: .targetNotFound,
                code: "INSTANCE_NOT_FOUND",
                message: "Instance '\(target.instanceID)' was not returned by AWS."
            )
        }
        return snap
    }

    private func makeWaiter() -> EC2Waiter {
        EC2Waiter(
            ec2Service: ec2Service,
            reachability: reachability,
            pollInterval: pollInterval,
            sleep: sleep,
            now: now
        )
    }

    private func mapWaitError(_ error: WaitError) -> CLIAppError {
        switch error {
        case .instanceNotFound(let id):
            return CLIAppError(exitCode: .targetNotFound, code: "INSTANCE_NOT_FOUND", message: "Instance not found: \(id)")
        case .unexpectedTerminalState:
            return CLIAppError(exitCode: .runtimeError, code: "UNEXPECTED_STATE", message: error.localizedDescription)
        case .timedOut(let goal, _, _, _):
            let hint = goal == .ready ? "Check Tailscale/security group or retry with --no-ssh-wait." : "Increase --timeout and retry."
            return CLIAppError(exitCode: .timeout, code: "TIMEOUT", message: error.localizedDescription, retryable: true, hint: hint)
        }
    }

    private func mapAWSError(_ error: AWSError) -> CLIAppError {
        switch error {
        case .cliNotFound:
            return CLIAppError(exitCode: .prerequisiteMissing, code: "CLI_NOT_FOUND", message: error.localizedDescription)
        case .timeout:
            return CLIAppError(exitCode: .timeout, code: "TIMEOUT", message: error.localizedDescription, retryable: true)
        case .commandFailed:
            return CLIAppError(exitCode: .runtimeError, code: "AWS_ERROR", message: error.localizedDescription, retryable: true)
        case .parseFailed:
            return CLIAppError(exitCode: .runtimeError, code: "PARSE_ERROR", message: error.localizedDescription)
        }
    }

    private func statusSymbol(state: InstanceState, ready: Bool, hasError: Bool) -> String {
        if hasError { return "🔴" }
        switch state {
        case .running: return ready ? "🟢" : "🟡"
        case .stopped: return "⚪️"
        case .pending, .stopping, .shuttingDown: return "🟡"
        case .terminated, .unknown: return "⚫️"
        }
    }

    private func emitActionOutput(command: String, output: ActionOutput, json: Bool) {
        if json {
            emitSuccess(command: command, data: output)
        } else {
            let prefix = output.dryRun ? "[dry-run] " : ""
            let suffix = output.alreadyInDesiredState ? " (already \(output.state.rawValue))" : ""
            let ssh = output.sshCommand.map { " · \($0)" } ?? ""
            io.writeStdout("\(prefix)\(output.target): \(output.state.rawValue)\(suffix)\(ssh)\n")
        }
    }

    private func emitSuccess<T: Encodable & Sendable>(command: String, data: T) {
        let envelope = CLISuccessEnvelope(command: command, data: data)
        io.writeStdout(encodeJSON(envelope) + "\n")
    }

    private func emitError(_ error: CLIAppError, command: String, json: Bool) {
        if json {
            let envelope = CLIErrorEnvelope(command: command, error: error.body)
            io.writeStdout(encodeJSON(envelope) + "\n")
        } else {
            io.writeStderr("error [\(error.body.code)]: \(error.body.message)\n")
            if let hint = error.body.hint {
                io.writeStderr("hint: \(hint)\n")
            }
        }
    }

    private func encodeJSON<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Output DTOs

public struct VersionOutput: Encodable, Sendable {
    public let version: String
    public let schemaVersion: Int
}

public struct AboutOutput: Encodable, Sendable {
    public let name: String
    public let version: String
    public let schemaVersion: Int
    public let summary: String
    public let author: String
    public let organization: String
    public let website: String
    public let repository: String
    public let license: String
    public let copyright: String
    public let awsCLIPath: String?
    public let configPath: String
    public let pricingCachePath: String
    public let costCachePath: String
}

public struct DoctorOutput: Encodable, Sendable {
    public let healthy: Bool
    public let version: String
    public let awsCLIPath: String?
    public let configuredAWSCLIPath: String?
    public let configPath: String
    public let configExists: Bool
    public let configValid: Bool
    public let configError: String?
    public let profilesCount: Int
    public let targetsCount: Int
    public let enabledTargetsCount: Int
}

public struct ListOutput: Encodable, Sendable {
    public let configPath: String
    public let targets: [EC2Target]
}

public struct TargetStatusItem: Encodable, Sendable, Equatable {
    public let name: String
    public let instanceID: String
    public let profile: String
    public let region: String?
    public let instanceType: String?
    public let launchTime: String?
    public let enabled: Bool
    public let state: InstanceState
    public let reachable: Bool
    public let ready: Bool
    public let publicIP: String?
    public let privateIP: String?
    public let sshHost: String?
    public let sshCommand: String?
    public let estimate: CostEstimate?
    public let error: String?
}

public struct StatusOutput: Encodable, Sendable {
    public let items: [TargetStatusItem]
}

public struct TargetEstimateItem: Encodable, Sendable, Equatable {
    public let name: String
    public let instanceID: String
    public let profile: String
    public let region: String?
    public let state: InstanceState
    public let instanceType: String?
    public let launchTime: String?
    public let estimate: CostEstimate?
    public let error: String?
}

public struct EstimateOutput: Encodable, Sendable {
    public let items: [TargetEstimateItem]
    public let runningHourlyBurnRateUSD: Double
    public let runningSessionTotalUSD: Double
    public let monthly24x7TotalUSD: Double
    public let monthlyWorkday8hTotalUSD: Double
}

public struct ActionOutput: Encodable, Sendable {
    public let target: String
    public let instanceID: String
    public let state: InstanceState
    public let reachable: Bool
    public let alreadyInDesiredState: Bool
    public let dryRun: Bool
    public let publicIP: String?
    public let privateIP: String?
    public let sshHost: String?
    public let sshCommand: String?
    public let elapsedSeconds: Double
}

public struct WaitOutput: Encodable, Sendable {
    public let target: String
    public let instanceID: String
    public let goal: WaitGoal
    public let state: InstanceState
    public let reachable: Bool
    public let publicIP: String?
    public let privateIP: String?
    public let sshHost: String?
    public let sshCommand: String?
    public let elapsedSeconds: Double
}

public struct SSHCmdOutput: Encodable, Sendable {
    public let target: String
    public let instanceID: String
    public let host: String
    public let port: UInt16
    public let user: String?
    public let command: String
    public let arguments: [String]
}

public struct ExecOutput: Encodable, Sendable {
    public let target: String
    public let instanceID: String
    public let host: String
    public let startedInstance: Bool
    public let remoteExitCode: Int32
    public let stdout: String
    public let stderr: String
    public let elapsedSeconds: Double
}

public struct ProfilesOutput: Encodable, Sendable {
    public let profiles: [AWSProfileInfo]
}

public struct DiscoverOutput: Encodable, Sendable {
    public let profile: String
    public let region: String?
    public let instances: [InstanceSnapshot]
}

public struct ConfigShowOutput: Encodable, Sendable {
    public let configPath: String
    public let settings: AppSettings
}

public struct ConfigMutationOutput: Encodable, Sendable {
    public let configPath: String
    public let added: [EC2Target]
    public let removed: [EC2Target]
}

public struct DescribeCommandSpec: Encodable, Sendable {
    public let name: String
    public let aliases: [String]
    public let summary: String
    public let usage: String
    public let mutating: Bool
}

public struct DescribeOutput: Encodable, Sendable {
    public let name: String
    public let version: String
    public let schemaVersion: Int
    public let globalFlags: [String]
    public let environmentVariables: [String: String]
    public let exitCodes: [String: Int32]
    public let commands: [DescribeCommandSpec]

    public static func current() -> DescribeOutput {
        DescribeOutput(
            name: "ec2bar",
            version: CLIVersion.current,
            schemaVersion: CLIVersion.schemaVersion,
            globalFlags: ["--json", "--config <path>", "--aws-cli <path>", "--help", "--version"],
            environmentVariables: [
                "EC2BAR_OUTPUT": "Set to 'json' to enable JSON output globally",
                "EC2BAR_CONFIG": "Override config.json path",
            ],
            exitCodes: [
                "ok": CLIExitCode.ok.rawValue,
                "runtimeError": CLIExitCode.runtimeError.rawValue,
                "usageError": CLIExitCode.usageError.rawValue,
                "targetNotFound": CLIExitCode.targetNotFound.rawValue,
                "timeout": CLIExitCode.timeout.rawValue,
                "prerequisiteMissing": CLIExitCode.prerequisiteMissing.rawValue,
            ],
            commands: [
                DescribeCommandSpec(name: "about", aliases: ["info"], summary: "Show ec2bar version, author, Zeta4Lab links, license, and local paths", usage: "ec2bar about [--json]", mutating: false),
                DescribeCommandSpec(name: "doctor", aliases: [], summary: "Check aws CLI, config file, and profile health", usage: "ec2bar doctor [--json]", mutating: false),
                DescribeCommandSpec(name: "list", aliases: ["ls"], summary: "List configured EC2 targets without calling AWS", usage: "ec2bar list [--all] [--json]", mutating: false),
                DescribeCommandSpec(name: "status", aliases: ["st"], summary: "Check live EC2 state and SSH TCP reachability", usage: "ec2bar status [target] [--all] [--no-reachability] [--json]", mutating: false),
                DescribeCommandSpec(name: "start", aliases: ["up"], summary: "Idempotently start an EC2 target and optionally wait until SSH-ready", usage: "ec2bar start <target> [--wait] [--timeout 180] [--no-ssh-wait] [--dry-run] [--json]", mutating: true),
                DescribeCommandSpec(name: "stop", aliases: ["down"], summary: "Idempotently stop an EC2 target (requires --yes)", usage: "ec2bar stop <target> --yes [--wait] [--timeout 180] [--dry-run] [--json]", mutating: true),
                DescribeCommandSpec(name: "wait", aliases: [], summary: "Wait until target reaches ready, running, or stopped", usage: "ec2bar wait <target> [--for ready|running|stopped] [--timeout 180] [--json]", mutating: false),
                DescribeCommandSpec(name: "ssh-cmd", aliases: ["ssh"], summary: "Print resolved SSH command and connection components", usage: "ec2bar ssh-cmd <target> [--json]", mutating: false),
                DescribeCommandSpec(name: "exec", aliases: ["run"], summary: "Run a remote command via SSH, optionally starting the instance first", usage: "ec2bar exec <target> [--ensure-running] [--wait-timeout 180] [--timeout 60] [--json] -- <cmd...>", mutating: true),
                DescribeCommandSpec(name: "estimate", aliases: ["est"], summary: "Free real-time EC2 uptime, hourly rate, session and monthly cost estimates", usage: "ec2bar estimate [target] [--all] [--no-pricing-api] [--json]", mutating: false),
                DescribeCommandSpec(name: "cost", aliases: [], summary: "On-demand AWS Cost Explorer actual billed cost ($0.01/request, cached 6h locally)", usage: "ec2bar cost [--profile <p>] [--period mtd|7d|30d] [--by service|none] [--refresh] [--json]", mutating: false),
                DescribeCommandSpec(name: "profiles", aliases: [], summary: "List AWS profiles discovered from ~/.aws", usage: "ec2bar profiles [--json]", mutating: false),
                DescribeCommandSpec(name: "discover", aliases: [], summary: "Query AWS EC2 for instances in a profile/region", usage: "ec2bar discover [--profile <p>] [--region <r>] [--json]", mutating: false),
                DescribeCommandSpec(name: "config show", aliases: [], summary: "Show current config path and targets", usage: "ec2bar config show [--json]", mutating: false),
                DescribeCommandSpec(name: "config add", aliases: [], summary: "Add an EC2 target to config.json", usage: "ec2bar config add --id <i-...> [--name <n>] [--profile <p>] [--region <r>] [--host-mode manual|publicIP|privateIP] [--host <h>] [--user <u>] [--port 22] [--no-reachability]", mutating: true),
                DescribeCommandSpec(name: "config remove", aliases: ["config rm"], summary: "Remove a target from config.json", usage: "ec2bar config remove <target>", mutating: true),
                DescribeCommandSpec(name: "config import", aliases: [], summary: "Import discovered EC2 instances into config.json", usage: "ec2bar config import [--profile <p>] [--region <r>] (--all | --id <i-...>) [--host-mode ...] [--user ...]", mutating: true),
                DescribeCommandSpec(name: "describe", aliases: [], summary: "Emit machine-readable CLI capability manifest", usage: "ec2bar describe --json", mutating: false),
            ]
        )
    }
}

enum HelpText {
    static func text(for topic: String?) -> String {
        switch topic {
        case "start", "up":
            return """
            Usage: ec2bar start <target> [--wait] [--timeout <sec>] [--no-ssh-wait] [--dry-run] [--json]

            Idempotently start an EC2 target.
              --wait, -w       Wait until running and SSH port is reachable (default timeout: 180s)
              --timeout <sec>  Max seconds to wait (default: 180)
              --no-ssh-wait    With --wait, stop waiting once EC2 state is 'running'
              --dry-run        Inspect current state without calling start-instances
            """
        case "stop", "down":
            return """
            Usage: ec2bar stop <target> --yes [--wait] [--timeout <sec>] [--dry-run] [--json]

            Idempotently stop an EC2 target. Requires --yes (-y) unless --dry-run is passed.
              --yes, -y        Confirm stopping the instance
              --wait, -w       Wait until EC2 state is 'stopped' (default timeout: 180s)
              --timeout <sec>  Max seconds to wait (default: 180)
              --dry-run        Inspect current state without calling stop-instances
            """
        case "exec", "run":
            return """
            Usage: ec2bar exec <target> [--ensure-running] [--wait-timeout <sec>] [--timeout <sec>] [--json] -- <command...>

            Execute a non-interactive remote command via SSH (BatchMode=yes).
              --ensure-running       Start the instance if stopped and wait until SSH-ready
              --wait-timeout <sec>   Max seconds to wait for instance readiness (default: 180)
              --timeout <sec>        Max seconds for remote command execution (default: 60)
            """
        case "cost":
            return """
            Usage: ec2bar cost [--profile <p>] [--period mtd|7d|30d] [--by service|none] [--refresh] [--json]

            Query actual billed AWS cost via Cost Explorer (ce:GetCostAndUsage).
            Note: AWS charges $0.01 per Cost Explorer API call; results are cached locally for 6 hours.
              --profile <p>          AWS profile (auto-selected if all enabled targets share one profile)
              --period mtd|7d|30d    Billing window in UTC (default: mtd)
              --by service|none      Group breakdown by AWS service or total only (default: service)
              --refresh              Bypass 6-hour local cache and force a fresh API request
            """
        case "estimate", "est":
            return """
            Usage: ec2bar estimate [target] [--all] [--no-pricing-api] [--json]

            Compute free ($0 API cost) real-time EC2 uptime, hourly rate, session and monthly estimates.
              --all, -a              Include disabled targets
              --no-pricing-api       Use built-in fallback rate table only (skip AWS Price List API)
            """
        case "config":
            return """
            Usage: ec2bar config <show|add|remove|import> [options]

              config show
              config add --id <i-...> [--name <n>] [--profile <p>] [--region <r>] [--host-mode manual|publicIP|privateIP] [--host <h>] [--user <u>] [--port 22] [--no-reachability]
              config remove <target>
              config import [--profile <p>] [--region <r>] (--all | --id <i-...>) [--host-mode ...] [--user ...]
            """
        default:
            return """
            ec2bar \(CLIVersion.current) — AWS EC2 menu bar & AI-agent-friendly CLI

            Usage: ec2bar [global options] <command> [command options]

            Global options:
              --json               Structured JSON output (or EC2BAR_OUTPUT=json)
              --config <path>      Override config.json path (or EC2BAR_CONFIG)
              --aws-cli <path>     Override aws CLI binary path
              -h, --help           Show help
              --version            Show version

            Commands:
              about (info)         Show ec2bar version, author, Zeta4Lab links, and paths
              doctor               Verify aws CLI, config, and profiles
              list (ls)            List configured targets (no AWS API call)
              status (st)          Live batched EC2 status and SSH reachability
              start (up)           Idempotently start target [--wait] [--timeout 180]
              stop (down)          Idempotently stop target --yes [--wait]
              wait                 Wait for ready|running|stopped [--for ready]
              ssh-cmd (ssh)        Print resolved SSH command
              exec (run)           Run remote command via SSH [--ensure-running] -- <cmd...>
              estimate (est)       Free real-time EC2 uptime & cost estimates
              cost                 On-demand AWS Cost Explorer billed cost (6h cache)
              profiles             List ~/.aws profiles
              discover             Discover live EC2 instances from AWS
              config               Manage targets (show, add, remove, import)
              describe             Machine-readable CLI manifest (use with --json)
            """
        }
    }
}
