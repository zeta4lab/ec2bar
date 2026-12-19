import EC2BarCore
import Foundation

public struct GlobalOptions: Sendable, Equatable {
    public var json: Bool
    public var configPath: String?
    public var awsCLIPath: String?

    public init(json: Bool = false, configPath: String? = nil, awsCLIPath: String? = nil) {
        self.json = json
        self.configPath = configPath
        self.awsCLIPath = awsCLIPath
    }
}

public enum CLICommand: Sendable, Equatable {
    case help(topic: String?)
    case version
    case about
    case describe
    case doctor
    case list(includeDisabled: Bool)
    case status(targetQuery: String?, includeDisabled: Bool, checkReachability: Bool)
    case start(targetQuery: String, wait: Bool, timeout: TimeInterval, waitForSSH: Bool, dryRun: Bool)
    case stop(targetQuery: String, yes: Bool, wait: Bool, timeout: TimeInterval, dryRun: Bool)
    case wait(targetQuery: String, goal: WaitGoal, timeout: TimeInterval)
    case sshCmd(targetQuery: String)
    case exec(targetQuery: String, ensureRunning: Bool, waitTimeout: TimeInterval, execTimeout: TimeInterval, remoteCommand: [String])
    case estimate(targetQuery: String?, includeDisabled: Bool, allowPricingAPI: Bool)
    case cost(profile: String?, period: CostPeriod, groupBy: CostGroupBy, forceRefresh: Bool)
    case profiles
    case discover(profile: String?, region: String?)
    case configShow
    case configAdd(
        name: String,
        instanceID: String,
        profile: String,
        region: String,
        hostMode: SSHHostMode,
        host: String,
        user: String,
        port: UInt16,
        checkReachability: Bool,
        enabled: Bool
    )
    case configRemove(targetQuery: String)
    case configImport(
        profile: String?,
        region: String?,
        instanceIDs: [String],
        importAll: Bool,
        hostMode: SSHHostMode,
        user: String
    )

    public var name: String {
        switch self {
        case .help: "help"
        case .version: "version"
        case .about: "about"
        case .describe: "describe"
        case .doctor: "doctor"
        case .list: "list"
        case .status: "status"
        case .start: "start"
        case .stop: "stop"
        case .wait: "wait"
        case .sshCmd: "ssh-cmd"
        case .exec: "exec"
        case .estimate: "estimate"
        case .cost: "cost"
        case .profiles: "profiles"
        case .discover: "discover"
        case .configShow: "config.show"
        case .configAdd: "config.add"
        case .configRemove: "config.remove"
        case .configImport: "config.import"
        }
    }
}

public struct ParsedInvocation: Sendable, Equatable {
    public let options: GlobalOptions
    public let command: CLICommand

    public init(options: GlobalOptions, command: CLICommand) {
        self.options = options
        self.command = command
    }
}

public enum CLIParser {
    public static func parse(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> ParsedInvocation {
        var options = GlobalOptions(
            json: environment["EC2BAR_OUTPUT"]?.lowercased() == "json",
            configPath: environment["EC2BAR_CONFIG"].flatMap { $0.isEmpty ? nil : $0 },
            awsCLIPath: nil
        )

        // Split on `--` so arguments after `--` (for `exec`) are never touched by global flag parsing.
        let dashIndex = arguments.firstIndex(of: "--")
        let head = dashIndex.map { Array(arguments[..<$0]) } ?? arguments
        let tail = dashIndex.map { Array(arguments[($0 + 1)...]) } ?? []

        // Extract global options anywhere in `head`.
        var remaining: [String] = []
        var idx = 0
        while idx < head.count {
            let arg = head[idx]
            switch arg {
            case "--json":
                options.json = true
                idx += 1
            case "--config":
                let val = try requireValue(for: arg, at: idx + 1, in: head)
                options.configPath = val
                idx += 2
            case "--aws-cli":
                let val = try requireValue(for: arg, at: idx + 1, in: head)
                options.awsCLIPath = val
                idx += 2
            default:
                remaining.append(arg)
                idx += 1
            }
        }

        guard let first = remaining.first else {
            return ParsedInvocation(options: options, command: .help(topic: nil))
        }

        if first == "-h" || first == "--help" || first == "help" {
            let topic = remaining.dropFirst().first
            return ParsedInvocation(options: options, command: .help(topic: topic))
        }

        if first == "--version" || first == "-v" || first == "version" {
            return ParsedInvocation(options: options, command: .version)
        }

        let subArgs = Array(remaining.dropFirst())
        if subArgs.contains("-h") || subArgs.contains("--help") {
            return ParsedInvocation(options: options, command: .help(topic: first))
        }

        switch first {
        case "about", "info":
            try ensureNoExtra(subArgs, command: "about")
            return ParsedInvocation(options: options, command: .about)

        case "describe":
            try ensureNoExtra(subArgs, command: "describe")
            return ParsedInvocation(options: options, command: .describe)

        case "doctor":
            try ensureNoExtra(subArgs, command: "doctor")
            return ParsedInvocation(options: options, command: .doctor)

        case "profiles":
            try ensureNoExtra(subArgs, command: "profiles")
            return ParsedInvocation(options: options, command: .profiles)

        case "list", "ls":
            var includeDisabled = false
            for arg in subArgs {
                if arg == "--all" || arg == "-a" {
                    includeDisabled = true
                } else {
                    throw usageError("Unknown option '\(arg)' for 'list'")
                }
            }
            return ParsedInvocation(options: options, command: .list(includeDisabled: includeDisabled))

        case "status", "st":
            var targetQuery: String?
            var includeDisabled = false
            var checkReachability = true
            for arg in subArgs {
                switch arg {
                case "--all", "-a":
                    includeDisabled = true
                case "--no-reachability":
                    checkReachability = false
                default:
                    if arg.hasPrefix("-") {
                        throw usageError("Unknown option '\(arg)' for 'status'")
                    }
                    if targetQuery != nil {
                        throw usageError("Unexpected extra argument '\(arg)' for 'status'")
                    }
                    targetQuery = arg
                }
            }
            return ParsedInvocation(
                options: options,
                command: .status(
                    targetQuery: targetQuery,
                    includeDisabled: includeDisabled,
                    checkReachability: checkReachability
                )
            )

        case "start", "up":
            var targetQuery: String?
            var wait = false
            var timeout: TimeInterval = 180
            var waitForSSH = true
            var dryRun = false
            var i = 0
            while i < subArgs.count {
                let arg = subArgs[i]
                switch arg {
                case "--wait", "-w":
                    wait = true
                    i += 1
                case "--timeout":
                    timeout = try parsePositiveDouble(for: arg, at: i + 1, in: subArgs)
                    i += 2
                case "--no-ssh-wait":
                    waitForSSH = false
                    i += 1
                case "--dry-run":
                    dryRun = true
                    i += 1
                default:
                    if arg.hasPrefix("-") {
                        throw usageError("Unknown option '\(arg)' for 'start'")
                    }
                    if targetQuery != nil {
                        throw usageError("Unexpected extra argument '\(arg)' for 'start'")
                    }
                    targetQuery = arg
                    i += 1
                }
            }
            guard let targetQuery else {
                throw usageError("Missing required <target> for 'start'", hint: "Usage: ec2bar start <target> [--wait] [--timeout 180] [--no-ssh-wait]")
            }
            return ParsedInvocation(
                options: options,
                command: .start(
                    targetQuery: targetQuery,
                    wait: wait,
                    timeout: timeout,
                    waitForSSH: waitForSSH,
                    dryRun: dryRun
                )
            )

        case "stop", "down":
            var targetQuery: String?
            var yes = false
            var wait = false
            var timeout: TimeInterval = 180
            var dryRun = false
            var i = 0
            while i < subArgs.count {
                let arg = subArgs[i]
                switch arg {
                case "--yes", "-y":
                    yes = true
                    i += 1
                case "--wait", "-w":
                    wait = true
                    i += 1
                case "--timeout":
                    timeout = try parsePositiveDouble(for: arg, at: i + 1, in: subArgs)
                    i += 2
                case "--dry-run":
                    dryRun = true
                    i += 1
                default:
                    if arg.hasPrefix("-") {
                        throw usageError("Unknown option '\(arg)' for 'stop'")
                    }
                    if targetQuery != nil {
                        throw usageError("Unexpected extra argument '\(arg)' for 'stop'")
                    }
                    targetQuery = arg
                    i += 1
                }
            }
            guard let targetQuery else {
                throw usageError("Missing required <target> for 'stop'", hint: "Usage: ec2bar stop <target> --yes [--wait] [--timeout 180]")
            }
            return ParsedInvocation(
                options: options,
                command: .stop(
                    targetQuery: targetQuery,
                    yes: yes,
                    wait: wait,
                    timeout: timeout,
                    dryRun: dryRun
                )
            )

        case "wait":
            var targetQuery: String?
            var goal: WaitGoal = .ready
            var timeout: TimeInterval = 180
            var i = 0
            while i < subArgs.count {
                let arg = subArgs[i]
                switch arg {
                case "--for":
                    let raw = try requireValue(for: arg, at: i + 1, in: subArgs)
                    guard let parsed = WaitGoal(rawValue: raw) else {
                        throw usageError("Invalid --for value '\(raw)'", hint: "Valid values: ready, running, stopped")
                    }
                    goal = parsed
                    i += 2
                case "--timeout":
                    timeout = try parsePositiveDouble(for: arg, at: i + 1, in: subArgs)
                    i += 2
                default:
                    if arg.hasPrefix("-") {
                        throw usageError("Unknown option '\(arg)' for 'wait'")
                    }
                    if targetQuery != nil {
                        throw usageError("Unexpected extra argument '\(arg)' for 'wait'")
                    }
                    targetQuery = arg
                    i += 1
                }
            }
            guard let targetQuery else {
                throw usageError("Missing required <target> for 'wait'", hint: "Usage: ec2bar wait <target> [--for ready|running|stopped] [--timeout 180]")
            }
            return ParsedInvocation(options: options, command: .wait(targetQuery: targetQuery, goal: goal, timeout: timeout))

        case "ssh-cmd", "ssh":
            var targetQuery: String?
            for arg in subArgs {
                if arg.hasPrefix("-") {
                    throw usageError("Unknown option '\(arg)' for 'ssh-cmd'")
                }
                if targetQuery != nil {
                    throw usageError("Unexpected extra argument '\(arg)' for 'ssh-cmd'")
                }
                targetQuery = arg
            }
            guard let targetQuery else {
                throw usageError("Missing required <target> for 'ssh-cmd'", hint: "Usage: ec2bar ssh-cmd <target>")
            }
            return ParsedInvocation(options: options, command: .sshCmd(targetQuery: targetQuery))

        case "exec", "run":
            var targetQuery: String?
            var ensureRunning = false
            var waitTimeout: TimeInterval = 180
            var execTimeout: TimeInterval = 60
            var inlineCommand: [String] = []
            var i = 0
            while i < subArgs.count {
                let arg = subArgs[i]
                if targetQuery != nil && !arg.hasPrefix("-") && tail.isEmpty {
                    inlineCommand.append(contentsOf: subArgs[i...])
                    break
                }
                switch arg {
                case "--ensure-running", "--up":
                    ensureRunning = true
                    i += 1
                case "--wait-timeout":
                    waitTimeout = try parsePositiveDouble(for: arg, at: i + 1, in: subArgs)
                    i += 2
                case "--timeout":
                    execTimeout = try parsePositiveDouble(for: arg, at: i + 1, in: subArgs)
                    i += 2
                default:
                    if arg.hasPrefix("-") {
                        throw usageError("Unknown option '\(arg)' for 'exec'")
                    }
                    if targetQuery == nil {
                        targetQuery = arg
                        i += 1
                    } else {
                        inlineCommand.append(arg)
                        i += 1
                    }
                }
            }
            guard let targetQuery else {
                throw usageError("Missing required <target> for 'exec'", hint: "Usage: ec2bar exec <target> [--ensure-running] -- <command...>")
            }
            let remoteCommand = tail.isEmpty ? inlineCommand : tail
            guard !remoteCommand.isEmpty else {
                throw usageError("Missing remote command for 'exec'", hint: "Pass the command after '--', e.g. ec2bar exec dev-box -- uname -a")
            }
            return ParsedInvocation(
                options: options,
                command: .exec(
                    targetQuery: targetQuery,
                    ensureRunning: ensureRunning,
                    waitTimeout: waitTimeout,
                    execTimeout: execTimeout,
                    remoteCommand: remoteCommand
                )
            )

        case "discover":
            var profile: String?
            var region: String?
            var i = 0
            while i < subArgs.count {
                let arg = subArgs[i]
                switch arg {
                case "--profile":
                    profile = try requireValue(for: arg, at: i + 1, in: subArgs)
                    i += 2
                case "--region":
                    region = try requireValue(for: arg, at: i + 1, in: subArgs)
                    i += 2
                default:
                    throw usageError("Unknown argument '\(arg)' for 'discover'")
                }
            }
            return ParsedInvocation(options: options, command: .discover(profile: profile, region: region))

        case "estimate", "est":
            var targetQuery: String?
            var includeDisabled = false
            var allowPricingAPI = true
            for arg in subArgs {
                switch arg {
                case "--all", "-a":
                    includeDisabled = true
                case "--no-pricing-api":
                    allowPricingAPI = false
                default:
                    if arg.hasPrefix("-") {
                        throw usageError("Unknown option '\(arg)' for 'estimate'")
                    }
                    if targetQuery != nil {
                        throw usageError("Unexpected extra argument '\(arg)' for 'estimate'")
                    }
                    targetQuery = arg
                }
            }
            return ParsedInvocation(
                options: options,
                command: .estimate(
                    targetQuery: targetQuery,
                    includeDisabled: includeDisabled,
                    allowPricingAPI: allowPricingAPI
                )
            )

        case "cost":
            var profile: String?
            var period: CostPeriod = .mtd
            var groupBy: CostGroupBy = .service
            var forceRefresh = false
            var i = 0
            while i < subArgs.count {
                let arg = subArgs[i]
                switch arg {
                case "--profile":
                    profile = try requireValue(for: arg, at: i + 1, in: subArgs)
                    i += 2
                case "--period":
                    let raw = try requireValue(for: arg, at: i + 1, in: subArgs)
                    guard let parsed = CostPeriod(rawValue: raw) else {
                        throw usageError("Invalid --period '\(raw)'", hint: "Valid values: mtd, 7d, 30d")
                    }
                    period = parsed
                    i += 2
                case "--by":
                    let raw = try requireValue(for: arg, at: i + 1, in: subArgs)
                    guard let parsed = CostGroupBy(rawValue: raw) else {
                        throw usageError("Invalid --by '\(raw)'", hint: "Valid values: service, none")
                    }
                    groupBy = parsed
                    i += 2
                case "--refresh":
                    forceRefresh = true
                    i += 1
                default:
                    throw usageError("Unknown option '\(arg)' for 'cost'")
                }
            }
            return ParsedInvocation(
                options: options,
                command: .cost(profile: profile, period: period, groupBy: groupBy, forceRefresh: forceRefresh)
            )

        case "config":
            return try parseConfig(subArgs: subArgs, options: options)

        default:
            throw usageError("Unknown command '\(first)'", hint: "Run 'ec2bar --help' or 'ec2bar describe --json' to list available commands.")
        }
    }

    private static func parseConfig(subArgs: [String], options: GlobalOptions) throws -> ParsedInvocation {
        guard let action = subArgs.first else {
            return ParsedInvocation(options: options, command: .help(topic: "config"))
        }
        let rest = Array(subArgs.dropFirst())

        switch action {
        case "show":
            try ensureNoExtra(rest, command: "config show")
            return ParsedInvocation(options: options, command: .configShow)

        case "add":
            var name = ""
            var instanceID = ""
            var profile = ""
            var region = ""
            var hostMode: SSHHostMode = .publicIP
            var host = ""
            var user = ""
            var port: UInt16 = 22
            var checkReachability = true
            var enabled = true
            var i = 0
            while i < rest.count {
                let arg = rest[i]
                switch arg {
                case "--name":
                    name = try requireValue(for: arg, at: i + 1, in: rest)
                    i += 2
                case "--id", "--instance-id":
                    instanceID = try requireValue(for: arg, at: i + 1, in: rest)
                    i += 2
                case "--profile":
                    profile = try requireValue(for: arg, at: i + 1, in: rest)
                    i += 2
                case "--region":
                    region = try requireValue(for: arg, at: i + 1, in: rest)
                    i += 2
                case "--host-mode":
                    let raw = try requireValue(for: arg, at: i + 1, in: rest)
                    guard let parsed = SSHHostMode(rawValue: raw) else {
                        throw usageError("Invalid --host-mode '\(raw)'", hint: "Valid values: manual, publicIP, privateIP")
                    }
                    hostMode = parsed
                    i += 2
                case "--host":
                    host = try requireValue(for: arg, at: i + 1, in: rest)
                    i += 2
                case "--user":
                    user = try requireValue(for: arg, at: i + 1, in: rest)
                    i += 2
                case "--port":
                    let raw = try requireValue(for: arg, at: i + 1, in: rest)
                    guard let parsed = UInt16(raw), parsed > 0 else {
                        throw usageError("Invalid --port '\(raw)'")
                    }
                    port = parsed
                    i += 2
                case "--no-reachability":
                    checkReachability = false
                    i += 1
                case "--disabled":
                    enabled = false
                    i += 1
                default:
                    throw usageError("Unknown option '\(arg)' for 'config add'")
                }
            }
            guard !instanceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw usageError("Missing required --id <instance-id> for 'config add'")
            }
            if hostMode == .manual && host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw usageError("--host is required when --host-mode is 'manual'")
            }
            return ParsedInvocation(
                options: options,
                command: .configAdd(
                    name: name,
                    instanceID: instanceID,
                    profile: profile,
                    region: region,
                    hostMode: hostMode,
                    host: host,
                    user: user,
                    port: port,
                    checkReachability: checkReachability,
                    enabled: enabled
                )
            )

        case "remove", "rm":
            guard rest.count == 1, !rest[0].hasPrefix("-") else {
                throw usageError("Usage: ec2bar config remove <target>")
            }
            return ParsedInvocation(options: options, command: .configRemove(targetQuery: rest[0]))

        case "import":
            var profile: String?
            var region: String?
            var instanceIDs: [String] = []
            var importAll = false
            var hostMode: SSHHostMode = .publicIP
            var user = ""
            var i = 0
            while i < rest.count {
                let arg = rest[i]
                switch arg {
                case "--profile":
                    profile = try requireValue(for: arg, at: i + 1, in: rest)
                    i += 2
                case "--region":
                    region = try requireValue(for: arg, at: i + 1, in: rest)
                    i += 2
                case "--id", "--instance-id":
                    instanceIDs.append(try requireValue(for: arg, at: i + 1, in: rest))
                    i += 2
                case "--all":
                    importAll = true
                    i += 1
                case "--host-mode":
                    let raw = try requireValue(for: arg, at: i + 1, in: rest)
                    guard let parsed = SSHHostMode(rawValue: raw) else {
                        throw usageError("Invalid --host-mode '\(raw)'", hint: "Valid values: manual, publicIP, privateIP")
                    }
                    hostMode = parsed
                    i += 2
                case "--user":
                    user = try requireValue(for: arg, at: i + 1, in: rest)
                    i += 2
                default:
                    throw usageError("Unknown option '\(arg)' for 'config import'")
                }
            }
            if !importAll && instanceIDs.isEmpty {
                throw usageError("Specify either --all or one or more --id <instance-id> for 'config import'")
            }
            return ParsedInvocation(
                options: options,
                command: .configImport(
                    profile: profile,
                    region: region,
                    instanceIDs: instanceIDs,
                    importAll: importAll,
                    hostMode: hostMode,
                    user: user
                )
            )

        default:
            throw usageError("Unknown config subcommand '\(action)'", hint: "Valid subcommands: show, add, remove, import")
        }
    }

    private static func requireValue(for flag: String, at index: Int, in args: [String]) throws -> String {
        guard index < args.count else {
            throw usageError("Option '\(flag)' requires a value")
        }
        return args[index]
    }

    private static func parsePositiveDouble(for flag: String, at index: Int, in args: [String]) throws -> TimeInterval {
        let raw = try requireValue(for: flag, at: index, in: args)
        guard let value = Double(raw), value > 0 else {
            throw usageError("Option '\(flag)' expects a positive number, got '\(raw)'")
        }
        return value
    }

    private static func ensureNoExtra(_ args: [String], command: String) throws {
        if let first = args.first {
            throw usageError("Unexpected argument '\(first)' for '\(command)'")
        }
    }

    private static func usageError(_ message: String, hint: String? = nil) -> CLIAppError {
        CLIAppError(exitCode: .usageError, code: "INVALID_ARGUMENTS", message: message, retryable: false, hint: hint)
    }
}
