import EC2BarCore
import Foundation

public enum CLIVersion {
    public static let current = AppMetadata.version
    public static let schemaVersion = 1
}

public enum CLIExitCode: Int32, Sendable, Codable, Equatable {
    case ok = 0
    case runtimeError = 1
    case usageError = 2
    case targetNotFound = 3
    case timeout = 4
    case prerequisiteMissing = 5
}

public struct CLIErrorBody: Sendable, Codable, Equatable {
    public let code: String
    public let message: String
    public let retryable: Bool
    public let hint: String?

    public init(code: String, message: String, retryable: Bool = false, hint: String? = nil) {
        self.code = code
        self.message = message
        self.retryable = retryable
        self.hint = hint
    }
}

public struct CLIAppError: Error, Sendable, Equatable {
    public let exitCode: CLIExitCode
    public let body: CLIErrorBody

    public init(exitCode: CLIExitCode, code: String, message: String, retryable: Bool = false, hint: String? = nil) {
        self.exitCode = exitCode
        self.body = CLIErrorBody(code: code, message: message, retryable: retryable, hint: hint)
    }
}

public struct CLISuccessEnvelope<T: Encodable & Sendable>: Encodable, Sendable {
    public let schemaVersion: Int
    public let ok: Bool
    public let command: String
    public let data: T

    public init(command: String, data: T) {
        self.schemaVersion = CLIVersion.schemaVersion
        self.ok = true
        self.command = command
        self.data = data
    }
}

public struct CLIErrorEnvelope: Encodable, Sendable {
    public let schemaVersion: Int
    public let ok: Bool
    public let command: String
    public let error: CLIErrorBody

    public init(command: String, error: CLIErrorBody) {
        self.schemaVersion = CLIVersion.schemaVersion
        self.ok = false
        self.command = command
        self.error = error
    }
}

public protocol CLIIO: Sendable {
    func writeStdout(_ text: String)
    func writeStderr(_ text: String)
}

public struct StandardCLIIO: CLIIO, Sendable {
    public init() {}

    public func writeStdout(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
    }

    public func writeStderr(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }
}

public final class BufferCLIIO: CLIIO, @unchecked Sendable {
    private let lock = NSLock()
    private var outBuffer = ""
    private var errBuffer = ""

    public init() {}

    public var stdout: String {
        lock.lock()
        defer { lock.unlock() }
        return outBuffer
    }

    public var stderr: String {
        lock.lock()
        defer { lock.unlock() }
        return errBuffer
    }

    public func writeStdout(_ text: String) {
        lock.lock()
        outBuffer += text
        lock.unlock()
    }

    public func writeStderr(_ text: String) {
        lock.lock()
        errBuffer += text
        lock.unlock()
    }
}
