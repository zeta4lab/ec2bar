import Foundation

public enum AWSError: LocalizedError, Sendable, Equatable {
    case cliNotFound(String?)
    case timeout(seconds: Int)
    case commandFailed(exitCode: Int32, message: String)
    case parseFailed(String)

    public var errorDescription: String? {
        switch self {
        case .cliNotFound(let custom):
            if let custom, !custom.isEmpty {
                return "지정한 aws CLI를 찾을 수 없습니다: \(custom)"
            }
            return "aws CLI를 찾을 수 없습니다. 설정에서 경로를 지정하세요."
        case .timeout(let seconds):
            return "aws CLI 응답 시간 초과 (\(seconds)초)"
        case .commandFailed(let code, let message):
            return message.isEmpty ? "aws CLI 오류 (exit \(code))" : message
        case .parseFailed(let detail):
            return "AWS 응답 파싱 실패: \(detail)"
        }
    }
}

public protocol EC2Service: Sendable {
    func describeInstances(
        instanceIDs: [String],
        profile: String?,
        region: String?,
        cliPath: String
    ) async throws -> [String: InstanceSnapshot]

    func listInstances(
        profile: String?,
        region: String?,
        cliPath: String
    ) async throws -> [InstanceSnapshot]

    func startInstance(
        instanceID: String,
        profile: String?,
        region: String?,
        cliPath: String
    ) async throws

    func stopInstance(
        instanceID: String,
        profile: String?,
        region: String?,
        cliPath: String
    ) async throws
}

public struct AWSClient: EC2Service, Sendable {
    public let defaultTimeout: TimeInterval

    public init(defaultTimeout: TimeInterval = 20) {
        self.defaultTimeout = defaultTimeout
    }

    public func describeInstances(
        instanceIDs: [String],
        profile: String?,
        region: String?,
        cliPath: String
    ) async throws -> [String: InstanceSnapshot] {
        guard !instanceIDs.isEmpty else { return [:] }
        var args = ["ec2", "describe-instances", "--instance-ids"]
        args.append(contentsOf: instanceIDs)
        let data = try await run(args: args, profile: profile, region: region, cliPath: cliPath, timeout: defaultTimeout)
        let snapshots = try Self.parseDescribeInstancesJSON(data)
        var map: [String: InstanceSnapshot] = [:]
        for snap in snapshots {
            map[snap.instanceID] = snap
        }
        return map
    }

    public func listInstances(
        profile: String?,
        region: String?,
        cliPath: String
    ) async throws -> [InstanceSnapshot] {
        let args = [
            "ec2", "describe-instances",
            "--filters", "Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down",
        ]
        let data = try await run(args: args, profile: profile, region: region, cliPath: cliPath, timeout: max(defaultTimeout, 30))
        return try Self.parseDescribeInstancesJSON(data)
            .sorted { lhs, rhs in
                let lName = lhs.name ?? lhs.instanceID
                let rName = rhs.name ?? rhs.instanceID
                return lName.localizedCaseInsensitiveCompare(rName) == .orderedAscending
            }
    }

    public func startInstance(
        instanceID: String,
        profile: String?,
        region: String?,
        cliPath: String
    ) async throws {
        _ = try await run(
            args: ["ec2", "start-instances", "--instance-ids", instanceID],
            profile: profile,
            region: region,
            cliPath: cliPath,
            timeout: defaultTimeout
        )
    }

    public func stopInstance(
        instanceID: String,
        profile: String?,
        region: String?,
        cliPath: String
    ) async throws {
        _ = try await run(
            args: ["ec2", "stop-instances", "--instance-ids", instanceID],
            profile: profile,
            region: region,
            cliPath: cliPath,
            timeout: defaultTimeout
        )
    }

    public static func parseDescribeInstancesJSON(_ data: Data) throws -> [InstanceSnapshot] {
        struct Response: Decodable {
            struct Reservation: Decodable {
                let Instances: [Instance]?
            }
            struct Instance: Decodable {
                struct State: Decodable { let Name: String? }
                struct Tag: Decodable { let Key: String?; let Value: String? }
                struct Placement: Decodable { let AvailabilityZone: String? }

                let InstanceId: String
                let State: State?
                let InstanceType: String?
                let PublicIpAddress: String?
                let PrivateIpAddress: String?
                let Placement: Placement?
                let LaunchTime: String?
                let Tags: [Tag]?
            }
            let Reservations: [Reservation]?
        }

        let decoded: Response
        do {
            decoded = try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw AWSError.parseFailed(error.localizedDescription)
        }

        var results: [InstanceSnapshot] = []
        for reservation in decoded.Reservations ?? [] {
            for instance in reservation.Instances ?? [] {
                let state = instance.State?.Name.flatMap(InstanceState.init(rawValue:)) ?? .unknown
                let name = instance.Tags?.first(where: { $0.Key == "Name" })?.Value
                results.append(
                    InstanceSnapshot(
                        instanceID: instance.InstanceId,
                        name: name?.isEmpty == true ? nil : name,
                        state: state,
                        instanceType: instance.InstanceType,
                        publicIP: instance.PublicIpAddress,
                        privateIP: instance.PrivateIpAddress,
                        availabilityZone: instance.Placement?.AvailabilityZone,
                        launchTime: instance.LaunchTime.flatMap(Self.parseISO8601Date)
                    )
                )
            }
        }
        return results
    }

    static func parseISO8601Date(_ raw: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: raw) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }

    private func run(
        args: [String],
        profile: String?,
        region: String?,
        cliPath: String,
        timeout: TimeInterval
    ) async throws -> Data {
        var fullArgs = args
        if let profile, !profile.isEmpty {
            fullArgs.append(contentsOf: ["--profile", profile])
        }
        if let region, !region.isEmpty {
            fullArgs.append(contentsOf: ["--region", region])
        }
        fullArgs.append(contentsOf: ["--output", "json", "--no-cli-pager"])

        let output = try await ProcessRunner.runCapturingOutput(
            executablePath: cliPath,
            arguments: fullArgs,
            timeout: timeout
        )
        if output.exitCode == 0 {
            return output.stdout
        }
        let errText = String(decoding: output.stderr, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        throw AWSError.commandFailed(exitCode: output.exitCode, message: errText)
    }
}

public struct ProcessOutput: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data

    public init(exitCode: Int32, stdout: Data, stderr: Data) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum ProcessRunner {
    public static func runCapturingOutput(
        executablePath: String,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> ProcessOutput {
        let holder = ProcessBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executablePath)
                process.arguments = arguments

                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe

                holder.setProcess(process)

                let state = CompletionState()
                let outDataBox = DataBox()
                let errDataBox = DataBox()
                let readGroup = DispatchGroup()

                let finish: @Sendable (Result<ProcessOutput, Error>) -> Void = { result in
                    guard state.claim() else { return }
                    holder.cancelTimeout()
                    cont.resume(with: result)
                }

                let timeoutWork = DispatchWorkItem {
                    if process.isRunning {
                        process.terminate()
                    }
                    finish(.failure(AWSError.timeout(seconds: max(1, Int(timeout.rounded())))))
                }
                holder.setTimeout(timeoutWork)

                process.terminationHandler = { proc in
                    readGroup.notify(queue: .global(qos: .utility)) {
                        if holder.wasCancelled {
                            finish(.failure(CancellationError()))
                            return
                        }
                        finish(.success(ProcessOutput(
                            exitCode: proc.terminationStatus,
                            stdout: outDataBox.get(),
                            stderr: errDataBox.get()
                        )))
                    }
                }

                do {
                    try process.run()
                } catch {
                    finish(.failure(error))
                    return
                }

                // Drain stdout and stderr concurrently so large outputs never deadlock pipe buffers.
                readGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    outDataBox.set(outPipe.fileHandleForReading.readDataToEndOfFile())
                    readGroup.leave()
                }

                readGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    errDataBox.set(errPipe.fileHandleForReading.readDataToEndOfFile())
                    readGroup.leave()
                }

                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timeoutWork)
            }
        } onCancel: {
            holder.terminate()
        }
    }
}

private final class CompletionState: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if completed { return false }
        completed = true
        return true
    }
}

private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ newData: Data) {
        lock.lock()
        data = newData
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

private final class ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var timeoutWork: DispatchWorkItem?
    private var cancelled = false

    var wasCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func setProcess(_ process: Process) {
        lock.lock()
        self.process = process
        lock.unlock()
    }

    func setTimeout(_ work: DispatchWorkItem) {
        lock.lock()
        self.timeoutWork = work
        lock.unlock()
    }

    func cancelTimeout() {
        lock.lock()
        let work = timeoutWork
        timeoutWork = nil
        lock.unlock()
        work?.cancel()
    }

    func terminate() {
        lock.lock()
        cancelled = true
        let proc = process
        let work = timeoutWork
        timeoutWork = nil
        lock.unlock()
        work?.cancel()
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }
}
