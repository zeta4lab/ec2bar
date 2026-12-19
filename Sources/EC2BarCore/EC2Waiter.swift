import Foundation

public enum WaitGoal: String, Sendable, Codable, Equatable, CaseIterable {
    case ready
    case running
    case stopped
}

public struct WaitResult: Sendable, Equatable {
    public let snapshot: InstanceSnapshot
    public let reachable: Bool
    public let resolvedSSHHost: String?
    public let elapsedSeconds: Double

    public init(
        snapshot: InstanceSnapshot,
        reachable: Bool,
        resolvedSSHHost: String?,
        elapsedSeconds: Double
    ) {
        self.snapshot = snapshot
        self.reachable = reachable
        self.resolvedSSHHost = resolvedSSHHost
        self.elapsedSeconds = elapsedSeconds
    }
}

public enum WaitError: LocalizedError, Sendable, Equatable {
    case instanceNotFound(String)
    case unexpectedTerminalState(InstanceState)
    case timedOut(goal: WaitGoal, timeoutSeconds: Int, lastState: InstanceState, reachable: Bool)

    public var errorDescription: String? {
        switch self {
        case .instanceNotFound(let id):
            return "AWS에서 인스턴스를 찾을 수 없습니다: \(id)"
        case .unexpectedTerminalState(let state):
            return "인스턴스가 예상치 못한 종료 상태입니다: \(state.rawValue)"
        case .timedOut(let goal, let timeout, let state, let reachable):
            return "\(timeout)초 내에 '\(goal.rawValue)' 상태에 도달하지 못했습니다 (마지막 상태: \(state.rawValue), ssh 도달: \(reachable))"
        }
    }
}

public struct EC2Waiter: Sendable {
    public let ec2Service: any EC2Service
    public let reachability: any ReachabilityChecking
    public let pollInterval: TimeInterval
    public let sshProbeTimeout: TimeInterval
    public let sleep: @Sendable (TimeInterval) async throws -> Void
    public let now: @Sendable () -> Date

    public init(
        ec2Service: any EC2Service,
        reachability: any ReachabilityChecking,
        pollInterval: TimeInterval = 3,
        sshProbeTimeout: TimeInterval = 3,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.ec2Service = ec2Service
        self.reachability = reachability
        self.pollInterval = pollInterval
        self.sshProbeTimeout = sshProbeTimeout
        self.sleep = sleep
        self.now = now
    }

    public func wait(
        for target: EC2Target,
        goal: WaitGoal,
        cliPath: String,
        timeout: TimeInterval = 180,
        checkSSHReachability: Bool? = nil
    ) async throws -> WaitResult {
        let start = now()
        let deadline = start.addingTimeInterval(max(1, timeout))
        let shouldCheckSSH = (goal == .ready) && (checkSSHReachability ?? target.checkSSHReachability)

        var lastState: InstanceState = .unknown
        var lastReachable = false

        while true {
            try Task.checkCancellation()

            let snaps = try await ec2Service.describeInstances(
                instanceIDs: [target.instanceID],
                profile: target.normalizedProfile,
                region: target.normalizedRegion,
                cliPath: cliPath
            )

            guard let snap = snaps[target.instanceID] else {
                throw WaitError.instanceNotFound(target.instanceID)
            }

            lastState = snap.state
            let host = target.resolvedSSHHost(publicIP: snap.publicIP, privateIP: snap.privateIP)
            var reachable = false

            if snap.state == .running && shouldCheckSSH, let host {
                reachable = await reachability.isTCPReachable(host: host, port: target.sshPort, timeout: sshProbeTimeout)
            }
            lastReachable = reachable

            switch goal {
            case .running:
                if snap.state == .running {
                    return WaitResult(
                        snapshot: snap,
                        reachable: reachable,
                        resolvedSSHHost: host,
                        elapsedSeconds: max(0, now().timeIntervalSince(start))
                    )
                }
                if snap.state == .terminated || snap.state == .shuttingDown {
                    throw WaitError.unexpectedTerminalState(snap.state)
                }

            case .ready:
                if snap.state == .running {
                    let readyNow = shouldCheckSSH ? (host != nil && reachable) : true
                    if readyNow {
                        return WaitResult(
                            snapshot: snap,
                            reachable: reachable,
                            resolvedSSHHost: host,
                            elapsedSeconds: max(0, now().timeIntervalSince(start))
                        )
                    }
                }
                if snap.state == .terminated || snap.state == .shuttingDown {
                    throw WaitError.unexpectedTerminalState(snap.state)
                }

            case .stopped:
                if snap.state == .stopped {
                    return WaitResult(
                        snapshot: snap,
                        reachable: false,
                        resolvedSSHHost: host,
                        elapsedSeconds: max(0, now().timeIntervalSince(start))
                    )
                }
                if snap.state == .terminated {
                    throw WaitError.unexpectedTerminalState(snap.state)
                }
            }

            let remaining = deadline.timeIntervalSince(now())
            if remaining <= 0 {
                throw WaitError.timedOut(
                    goal: goal,
                    timeoutSeconds: max(1, Int(timeout.rounded())),
                    lastState: lastState,
                    reachable: lastReachable
                )
            }

            try await sleep(min(pollInterval, remaining))
        }
    }
}
