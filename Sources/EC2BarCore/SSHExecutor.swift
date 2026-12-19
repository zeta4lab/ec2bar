import Foundation

public struct SSHExecResult: Sendable, Codable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let elapsedSeconds: Double

    public init(exitCode: Int32, stdout: String, stderr: String, elapsedSeconds: Double) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.elapsedSeconds = elapsedSeconds
    }
}

public protocol SSHExecuting: Sendable {
    func execute(
        target: EC2Target,
        resolvedHost: String,
        remoteCommand: [String],
        timeout: TimeInterval
    ) async throws -> SSHExecResult
}

public struct SystemSSHExecutor: SSHExecuting, Sendable {
    public let sshBinaryPath: String

    public init(sshBinaryPath: String = "/usr/bin/ssh") {
        self.sshBinaryPath = sshBinaryPath
    }

    public func execute(
        target: EC2Target,
        resolvedHost: String,
        remoteCommand: [String],
        timeout: TimeInterval = 60
    ) async throws -> SSHExecResult {
        guard FileManager.default.isExecutableFile(atPath: sshBinaryPath) else {
            throw AWSError.cliNotFound(sshBinaryPath)
        }

        var args = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
        ]
        args.append(contentsOf: target.sshArguments(resolvedHost: resolvedHost))
        args.append("--")
        args.append(contentsOf: remoteCommand)

        let started = Date()
        let output = try await ProcessRunner.runCapturingOutput(
            executablePath: sshBinaryPath,
            arguments: args,
            timeout: timeout
        )
        let elapsed = max(0, Date().timeIntervalSince(started))

        return SSHExecResult(
            exitCode: output.exitCode,
            stdout: String(decoding: output.stdout, as: UTF8.self),
            stderr: String(decoding: output.stderr, as: UTF8.self),
            elapsedSeconds: elapsed
        )
    }
}
