import Foundation

public enum InstanceState: String, Sendable, Codable, Equatable, Hashable {
    case pending
    case running
    case stopping
    case stopped
    case shuttingDown = "shutting-down"
    case terminated
    case unknown

    public var isTransitioning: Bool {
        self == .pending || self == .stopping || self == .shuttingDown
    }
}

public enum SSHHostMode: String, Sendable, Codable, CaseIterable, Equatable, Hashable {
    case manual
    case publicIP
    case privateIP

    public var label: String {
        switch self {
        case .manual: "수동 호스트 / SSH 별칭"
        case .publicIP: "EC2 Public IP 자동"
        case .privateIP: "EC2 Private IP 자동"
        }
    }
}

public struct EC2Target: Identifiable, Sendable, Codable, Equatable, Hashable {
    public var id: UUID
    public var name: String
    public var instanceID: String
    public var awsProfile: String
    public var region: String
    public var sshHostMode: SSHHostMode
    public var sshHost: String
    public var sshUser: String
    public var sshPort: UInt16
    public var checkSSHReachability: Bool
    public var enabled: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        instanceID: String,
        awsProfile: String = "",
        region: String = "",
        sshHostMode: SSHHostMode = .publicIP,
        sshHost: String = "",
        sshUser: String = "",
        sshPort: UInt16 = 22,
        checkSSHReachability: Bool = true,
        enabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.instanceID = instanceID
        self.awsProfile = awsProfile
        self.region = region
        self.sshHostMode = sshHostMode
        self.sshHost = sshHost
        self.sshUser = sshUser
        self.sshPort = sshPort
        self.checkSSHReachability = checkSSHReachability
        self.enabled = enabled
    }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? instanceID : trimmed
    }

    public var normalizedProfile: String? {
        let trimmed = awsProfile.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public var normalizedRegion: String? {
        let trimmed = region.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func resolvedSSHHost(publicIP: String?, privateIP: String?) -> String? {
        let raw: String?
        switch sshHostMode {
        case .manual:
            raw = sshHost
        case .publicIP:
            raw = publicIP
        case .privateIP:
            raw = privateIP
        }
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    public func sshArguments(resolvedHost: String) -> [String] {
        var args: [String] = []
        if sshPort != 22 {
            args.append("-p")
            args.append(String(sshPort))
        }
        let user = sshUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let destination = user.isEmpty ? resolvedHost : "\(user)@\(resolvedHost)"
        args.append(destination)
        return args
    }

    public func sshCommand(resolvedHost: String) -> String {
        var parts = ["ssh"]
        if sshPort != 22 {
            parts.append("-p")
            parts.append(String(sshPort))
        }
        let user = sshUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let destination = user.isEmpty ? resolvedHost : "\(user)@\(resolvedHost)"
        parts.append(shellQuote(destination))
        return parts.joined(separator: " ")
    }

    public func previewSSHCommand() -> String {
        let placeholder: String
        switch sshHostMode {
        case .manual:
            let trimmed = sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
            placeholder = trimmed.isEmpty ? "<host>" : trimmed
        case .publicIP:
            placeholder = "<public-ip>"
        case .privateIP:
            placeholder = "<private-ip>"
        }
        return sshCommand(resolvedHost: placeholder)
    }

    private func shellQuote(_ value: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._@:-"))
        if !value.isEmpty && value.unicodeScalars.allSatisfy({ safe.contains($0) }) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

public struct AppSettings: Sendable, Codable, Equatable {
    public var version: Int
    public var awsCLIPath: String
    public var targets: [EC2Target]

    public init(
        version: Int = 1,
        awsCLIPath: String = "",
        targets: [EC2Target] = []
    ) {
        self.version = version
        self.awsCLIPath = awsCLIPath
        self.targets = targets
    }
}

public struct TargetRuntimeState: Sendable, Equatable {
    public var state: InstanceState
    public var instanceType: String?
    public var availabilityZone: String?
    public var launchTime: Date?
    public var publicIP: String?
    public var privateIP: String?
    public var reachable: Bool
    public var costEstimate: CostEstimate?
    public var lastChecked: Date?
    public var lastError: String?
    public var busy: Bool

    public init(
        state: InstanceState = .unknown,
        instanceType: String? = nil,
        availabilityZone: String? = nil,
        launchTime: Date? = nil,
        publicIP: String? = nil,
        privateIP: String? = nil,
        reachable: Bool = false,
        costEstimate: CostEstimate? = nil,
        lastChecked: Date? = nil,
        lastError: String? = nil,
        busy: Bool = false
    ) {
        self.state = state
        self.instanceType = instanceType
        self.availabilityZone = availabilityZone
        self.launchTime = launchTime
        self.publicIP = publicIP
        self.privateIP = privateIP
        self.reachable = reachable
        self.costEstimate = costEstimate
        self.lastChecked = lastChecked
        self.lastError = lastError
        self.busy = busy
    }

    public func symbol(checkReachability: Bool) -> String {
        switch state {
        case .running:
            if checkReachability {
                return reachable ? "🟢" : "🟡"
            }
            return "🟢"
        case .stopped:
            return "⚪️"
        case .pending, .stopping, .shuttingDown:
            return "🟡"
        case .terminated, .unknown:
            return lastError == nil ? "⚫️" : "🔴"
        }
    }

    public func summary(checkReachability: Bool) -> String {
        switch state {
        case .running:
            if checkReachability {
                return reachable ? "실행 중 · ssh 가능" : "실행 중 · ssh 대기"
            }
            return "실행 중"
        case .stopped:
            return "정지됨"
        case .pending:
            return "시작하는 중…"
        case .stopping:
            return "정지하는 중…"
        case .shuttingDown:
            return "종료하는 중…"
        case .terminated:
            return "종료됨"
        case .unknown:
            return lastError == nil ? "상태 모름" : "확인 실패"
        }
    }
}

public struct InstanceSnapshot: Sendable, Codable, Equatable {
    public let instanceID: String
    public let name: String?
    public let state: InstanceState
    public let instanceType: String?
    public let publicIP: String?
    public let privateIP: String?
    public let availabilityZone: String?
    public let launchTime: Date?

    public init(
        instanceID: String,
        name: String? = nil,
        state: InstanceState,
        instanceType: String? = nil,
        publicIP: String? = nil,
        privateIP: String? = nil,
        availabilityZone: String? = nil,
        launchTime: Date? = nil
    ) {
        self.instanceID = instanceID
        self.name = name
        self.state = state
        self.instanceType = instanceType
        self.publicIP = publicIP
        self.privateIP = privateIP
        self.availabilityZone = availabilityZone
        self.launchTime = launchTime
    }

    public var derivedRegion: String? {
        guard let az = availabilityZone, az.count > 1, let last = az.last, last.isLetter else {
            return nil
        }
        return String(az.dropLast())
    }
}

public struct AWSProfileInfo: Identifiable, Sendable, Codable, Equatable, Hashable {
    public var id: String { name }
    public let name: String
    public let region: String?

    public init(name: String, region: String? = nil) {
        self.name = name
        self.region = region
    }
}
