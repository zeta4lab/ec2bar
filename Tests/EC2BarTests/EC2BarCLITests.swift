import Foundation
import XCTest
@testable import EC2BarCLICore
@testable import EC2BarCore

final class EC2BarCLITests: XCTestCase {
    private func makeTempConfigURL() -> (dir: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ec2bar-cli-test-\(UUID().uuidString)", isDirectory: true)
        return (dir, dir.appendingPathComponent("config.json"))
    }

    private func parseJSONObject(_ text: String) throws -> [String: Any] {
        let data = Data(text.utf8)
        let obj = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(obj as? [String: Any])
    }

    func testParserGlobalOptionsAnywhereAndEnvOverrides() throws {
        let parsed1 = try CLIParser.parse(
            arguments: ["up", "dev-box", "--wait", "--timeout", "90", "--json"],
            environment: [:]
        )
        XCTAssertTrue(parsed1.options.json)
        XCTAssertEqual(
            parsed1.command,
            .start(targetQuery: "dev-box", wait: true, timeout: 90, waitForSSH: true, dryRun: false)
        )

        let parsed2 = try CLIParser.parse(
            arguments: ["exec", "dev-box", "--ensure-running", "--", "git", "status", "--short"],
            environment: ["EC2BAR_OUTPUT": "json", "EC2BAR_CONFIG": "/tmp/custom.json"]
        )
        XCTAssertTrue(parsed2.options.json)
        XCTAssertEqual(parsed2.options.configPath, "/tmp/custom.json")
        XCTAssertEqual(
            parsed2.command,
            .exec(
                targetQuery: "dev-box",
                ensureRunning: true,
                waitTimeout: 180,
                execTimeout: 60,
                remoteCommand: ["git", "status", "--short"]
            )
        )
    }

    func testTargetResolverPriorityAndAmbiguity() throws {
        let t1 = EC2Target(name: "Dev", instanceID: "i-111")
        let t2 = EC2Target(name: "dev", instanceID: "i-222")
        let t3 = EC2Target(name: "prod", instanceID: "i-333")

        XCTAssertEqual(try TargetResolver.resolve(query: t3.id.uuidString, in: [t1, t2, t3]), t3)
        XCTAssertEqual(try TargetResolver.resolve(query: "i-111", in: [t1, t2, t3]), t1)
        XCTAssertEqual(try TargetResolver.resolve(query: "Dev", in: [t1, t2, t3]), t1)
        XCTAssertEqual(try TargetResolver.resolve(query: "PROD", in: [t1, t2, t3]), t3)

        XCTAssertThrowsError(try TargetResolver.resolve(query: "DEV", in: [t1, t2])) { err in
            guard case TargetResolutionError.ambiguous = err else {
                XCTFail("Expected ambiguous error, got \(err)")
                return
            }
        }

        XCTAssertThrowsError(try TargetResolver.resolve(query: "missing", in: [t1])) { err in
            guard case TargetResolutionError.notFound = err else {
                XCTFail("Expected notFound error, got \(err)")
                return
            }
        }
    }

    func testStopRequiresYesAndDryRunDoesNotCallAWS() async throws {
        let (dir, configURL) = makeTempConfigURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = EC2Target(name: "dev-box", instanceID: "i-111", sshHostMode: .manual, sshHost: "dev-box")
        try ConfigStore(fileURL: configURL).save(AppSettings(targets: [target]))

        let ec2 = ScriptedEC2Service(sequences: [
            "i-111": [InstanceSnapshot(instanceID: "i-111", name: "dev-box", state: .running)],
        ])
        let io = BufferCLIIO()
        let app = CLIApp(
            ec2Service: ec2,
            reachability: ScriptedReachability(results: [true]),
            sshExecutor: StubSSHExecutor(),
            cliResolver: { _ in "/mock/aws" },
            io: io,
            pollInterval: 0.01,
            sleep: { _ in }
        )

        // Missing --yes -> exit code 2
        let noYesCode = await app.run(arguments: ["stop", "dev-box", "--json", "--config", configURL.path])
        XCTAssertEqual(noYesCode, .usageError)
        let errJSON = try parseJSONObject(io.stdout)
        XCTAssertEqual(errJSON["ok"] as? Bool, false)
        let errObj = try XCTUnwrap(errJSON["error"] as? [String: Any])
        XCTAssertEqual(errObj["code"] as? String, "CONFIRMATION_REQUIRED")
        let stopCallsAfterReject = await ec2.stopCalls
        XCTAssertEqual(stopCallsAfterReject, 0)

        // --dry-run -> exit code 0, still 0 stop calls
        let dryIO = BufferCLIIO()
        let dryApp = CLIApp(
            ec2Service: ec2,
            reachability: ScriptedReachability(results: [true]),
            sshExecutor: StubSSHExecutor(),
            cliResolver: { _ in "/mock/aws" },
            io: dryIO,
            pollInterval: 0.01,
            sleep: { _ in }
        )
        let dryCode = await dryApp.run(arguments: ["stop", "dev-box", "--dry-run", "--json", "--config", configURL.path])
        XCTAssertEqual(dryCode, .ok)
        let dryJSON = try parseJSONObject(dryIO.stdout)
        XCTAssertEqual(dryJSON["ok"] as? Bool, true)
        let stopCallsAfterDry = await ec2.stopCalls
        XCTAssertEqual(stopCallsAfterDry, 0)
    }

    func testStartWithWaitTransitionsToReadyAndIsIdempotent() async throws {
        let (dir, configURL) = makeTempConfigURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = EC2Target(name: "dev-box", instanceID: "i-111", sshHostMode: .manual, sshHost: "dev-box")
        try ConfigStore(fileURL: configURL).save(AppSettings(targets: [target]))

        let ec2 = ScriptedEC2Service(sequences: [
            "i-111": [
                InstanceSnapshot(instanceID: "i-111", name: "dev-box", state: .stopped),
                InstanceSnapshot(instanceID: "i-111", name: "dev-box", state: .pending),
                InstanceSnapshot(instanceID: "i-111", name: "dev-box", state: .running),
                InstanceSnapshot(instanceID: "i-111", name: "dev-box", state: .running),
            ],
        ])
        let reach = ScriptedReachability(results: [false, true])
        let io = BufferCLIIO()
        let app = CLIApp(
            ec2Service: ec2,
            reachability: reach,
            sshExecutor: StubSSHExecutor(),
            cliResolver: { _ in "/mock/aws" },
            io: io,
            pollInterval: 0.01,
            sleep: { _ in }
        )

        let code = await app.run(arguments: ["start", "dev-box", "--wait", "--json", "--config", configURL.path])
        XCTAssertEqual(code, .ok)
        let startCalls = await ec2.startCalls
        XCTAssertEqual(startCalls, 1)

        let json = try parseJSONObject(io.stdout)
        XCTAssertEqual(json["ok"] as? Bool, true)
        let data = try XCTUnwrap(json["data"] as? [String: Any])
        XCTAssertEqual(data["state"] as? String, "running")
        XCTAssertEqual(data["reachable"] as? Bool, true)
        XCTAssertEqual(data["alreadyInDesiredState"] as? Bool, false)
        XCTAssertEqual(data["sshCommand"] as? String, "ssh dev-box")

        // Second start while already running should not call startInstance again.
        let io2 = BufferCLIIO()
        let app2 = CLIApp(
            ec2Service: ec2,
            reachability: ScriptedReachability(results: [true]),
            sshExecutor: StubSSHExecutor(),
            cliResolver: { _ in "/mock/aws" },
            io: io2,
            pollInterval: 0.01,
            sleep: { _ in }
        )
        let code2 = await app2.run(arguments: ["up", "dev-box", "--wait", "--json", "--config", configURL.path])
        XCTAssertEqual(code2, .ok)
        let startCalls2 = await ec2.startCalls
        XCTAssertEqual(startCalls2, 1)
        let json2 = try parseJSONObject(io2.stdout)
        let data2 = try XCTUnwrap(json2["data"] as? [String: Any])
        XCTAssertEqual(data2["alreadyInDesiredState"] as? Bool, true)
    }

    func testWaitTimeoutReturnsExitCode4() async throws {
        let (dir, configURL) = makeTempConfigURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = EC2Target(name: "dev-box", instanceID: "i-111", sshHostMode: .manual, sshHost: "dev-box")
        try ConfigStore(fileURL: configURL).save(AppSettings(targets: [target]))

        let ec2 = ScriptedEC2Service(sequences: [
            "i-111": [InstanceSnapshot(instanceID: "i-111", name: "dev-box", state: .running)],
        ])
        let clock = SteppingClock(step: 2)
        let io = BufferCLIIO()
        let app = CLIApp(
            ec2Service: ec2,
            reachability: ScriptedReachability(results: [false]),
            sshExecutor: StubSSHExecutor(),
            cliResolver: { _ in "/mock/aws" },
            io: io,
            pollInterval: 1,
            sleep: { _ in },
            now: { clock.tick() }
        )

        let code = await app.run(arguments: ["wait", "dev-box", "--for", "ready", "--timeout", "3", "--json", "--config", configURL.path])
        XCTAssertEqual(code, .timeout)
        let json = try parseJSONObject(io.stdout)
        XCTAssertEqual(json["ok"] as? Bool, false)
        let errObj = try XCTUnwrap(json["error"] as? [String: Any])
        XCTAssertEqual(errObj["code"] as? String, "TIMEOUT")
        XCTAssertEqual(errObj["retryable"] as? Bool, true)
    }

    func testExecWithEnsureRunningBootsAndRunsRemoteCommand() async throws {
        let (dir, configURL) = makeTempConfigURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = EC2Target(name: "gpu", instanceID: "i-gpu", sshHostMode: .publicIP, sshUser: "ubuntu")
        try ConfigStore(fileURL: configURL).save(AppSettings(targets: [target]))

        let ec2 = ScriptedEC2Service(sequences: [
            "i-gpu": [
                InstanceSnapshot(instanceID: "i-gpu", name: "gpu", state: .stopped),
                InstanceSnapshot(instanceID: "i-gpu", name: "gpu", state: .running, publicIP: "203.0.113.55"),
            ],
        ])
        let ssh = StubSSHExecutor(result: SSHExecResult(exitCode: 0, stdout: "ok\n", stderr: "", elapsedSeconds: 0.4))
        let io = BufferCLIIO()
        let app = CLIApp(
            ec2Service: ec2,
            reachability: ScriptedReachability(results: [true]),
            sshExecutor: ssh,
            cliResolver: { _ in "/mock/aws" },
            io: io,
            pollInterval: 0.01,
            sleep: { _ in }
        )

        let code = await app.run(arguments: ["exec", "gpu", "--ensure-running", "--json", "--config", configURL.path, "--", "echo", "ok"])
        XCTAssertEqual(code, .ok)

        let json = try parseJSONObject(io.stdout)
        let data = try XCTUnwrap(json["data"] as? [String: Any])
        XCTAssertEqual(data["startedInstance"] as? Bool, true)
        XCTAssertEqual(data["host"] as? String, "203.0.113.55")
        XCTAssertEqual(data["remoteExitCode"] as? Int, 0)
        XCTAssertEqual(data["stdout"] as? String, "ok\n")
    }

    func testConfigAddImportRemoveAndMonitorReload() async throws {
        let (dir, configURL) = makeTempConfigURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ec2 = ScriptedEC2Service(sequences: [
            "i-imp": [InstanceSnapshot(instanceID: "i-imp", name: "imported", state: .stopped)],
        ])
        let io = BufferCLIIO()
        let app = CLIApp(
            ec2Service: ec2,
            reachability: ScriptedReachability(results: [true]),
            sshExecutor: StubSSHExecutor(),
            cliResolver: { _ in "/mock/aws" },
            io: io,
            pollInterval: 0.01,
            sleep: { _ in }
        )

        let monitor = await MainActor.run {
            InstanceMonitor(
                store: ConfigStore(fileURL: configURL),
                ec2Service: ec2,
                reachability: ScriptedReachability(results: [true]),
                cliResolver: { _ in "/mock/aws" },
                autoStart: false
            )
        }

        let addCode = await app.run(arguments: [
            "config", "add",
            "--name", "box1",
            "--id", "i-box1",
            "--host-mode", "manual",
            "--host", "box1.ts.net",
            "--config", configURL.path,
            "--json",
        ])
        XCTAssertEqual(addCode, .ok)

        let reloaded = await MainActor.run { monitor.reloadSettingsIfChanged() }
        XCTAssertTrue(reloaded)
        let countAfterAdd = await MainActor.run { monitor.settings.targets.count }
        XCTAssertEqual(countAfterAdd, 1)

        let importIO = BufferCLIIO()
        let importApp = CLIApp(
            ec2Service: ec2,
            reachability: ScriptedReachability(results: [true]),
            sshExecutor: StubSSHExecutor(),
            cliResolver: { _ in "/mock/aws" },
            io: importIO,
            pollInterval: 0.01,
            sleep: { _ in }
        )
        let impCode = await importApp.run(arguments: ["config", "import", "--all", "--config", configURL.path, "--json"])
        XCTAssertEqual(impCode, .ok)

        let rmCode = await importApp.run(arguments: ["config", "remove", "box1", "--config", configURL.path, "--json"])
        XCTAssertEqual(rmCode, .ok)

        let loaded = try ConfigStore(fileURL: configURL).load()
        XCTAssertEqual(loaded.targets.map(\.instanceID), ["i-imp"])
    }

    func testDoctorMissingCLIReturnsExitCode5AndDescribeJSON() async throws {
        let (dir, configURL) = makeTempConfigURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let io = BufferCLIIO()
        let app = CLIApp(
            ec2Service: ScriptedEC2Service(sequences: [:]),
            reachability: ScriptedReachability(results: []),
            sshExecutor: StubSSHExecutor(),
            cliResolver: { _ in nil },
            profileDiscoverer: { [AWSProfileInfo(name: "default", region: "ap-northeast-2")] },
            io: io
        )

        let docCode = await app.run(arguments: ["doctor", "--json", "--config", configURL.path])
        XCTAssertEqual(docCode, .prerequisiteMissing)
        let docJSON = try parseJSONObject(io.stdout)
        let docData = try XCTUnwrap(docJSON["data"] as? [String: Any])
        XCTAssertEqual(docData["healthy"] as? Bool, false)
        XCTAssertEqual(docData["profilesCount"] as? Int, 1)

        let descIO = BufferCLIIO()
        let descApp = CLIApp(io: descIO)
        let descCode = await descApp.run(arguments: ["describe", "--json"])
        XCTAssertEqual(descCode, .ok)
        let descJSON = try parseJSONObject(descIO.stdout)
        XCTAssertEqual(descJSON["schemaVersion"] as? Int, 1)
        let descData = try XCTUnwrap(descJSON["data"] as? [String: Any])
        let commands = try XCTUnwrap(descData["commands"] as? [[String: Any]])
        XCTAssertTrue(commands.contains { ($0["name"] as? String) == "exec" })
        XCTAssertTrue(commands.contains { ($0["name"] as? String) == "about" })
    }

    func testAboutAndInfoCommands() async throws {
        let (dir, configURL) = makeTempConfigURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let io = BufferCLIIO()
        let app = CLIApp(
            cliResolver: { _ in "/opt/homebrew/bin/aws" },
            io: io
        )
        let code = await app.run(arguments: ["about", "--json", "--config", configURL.path])
        XCTAssertEqual(code, .ok)
        let json = try parseJSONObject(io.stdout)
        XCTAssertEqual(json["ok"] as? Bool, true)
        let data = try XCTUnwrap(json["data"] as? [String: Any])
        XCTAssertEqual(data["name"] as? String, "ec2bar")
        XCTAssertEqual(data["version"] as? String, AppMetadata.version)
        XCTAssertEqual(data["author"] as? String, "Kangyou Choi")
        XCTAssertEqual(data["organization"] as? String, "Zeta4Lab")
        XCTAssertEqual(data["website"] as? String, "https://zeta4.net")
        XCTAssertEqual(data["license"] as? String, "Apache-2.0")

        let textIO = BufferCLIIO()
        let textApp = CLIApp(cliResolver: { _ in "/opt/homebrew/bin/aws" }, io: textIO)
        let infoCode = await textApp.run(arguments: ["info", "--config", configURL.path])
        XCTAssertEqual(infoCode, .ok)
        XCTAssertTrue(textIO.stdout.contains("Kangyou Choi (Zeta4Lab)"))
        XCTAssertTrue(textIO.stdout.contains("https://zeta4.net"))
    }
}

private actor ScriptedEC2Service: EC2Service {
    private var sequences: [String: [InstanceSnapshot]]
    private var cursor: [String: Int] = [:]
    private(set) var describeCalls = 0
    private(set) var startCalls = 0
    private(set) var stopCalls = 0

    init(sequences: [String: [InstanceSnapshot]]) {
        self.sequences = sequences
    }

    func describeInstances(
        instanceIDs: [String],
        profile: String?,
        region: String?,
        cliPath: String
    ) async throws -> [String: InstanceSnapshot] {
        describeCalls += 1
        var out: [String: InstanceSnapshot] = [:]
        for id in instanceIDs {
            if let list = sequences[id], !list.isEmpty {
                let idx = min(cursor[id, default: 0], list.count - 1)
                out[id] = list[idx]
                cursor[id] = idx + 1
            }
        }
        return out
    }

    func listInstances(profile: String?, region: String?, cliPath: String) async throws -> [InstanceSnapshot] {
        sequences.values.compactMap(\.first)
    }

    func startInstance(instanceID: String, profile: String?, region: String?, cliPath: String) async throws {
        startCalls += 1
    }

    func stopInstance(instanceID: String, profile: String?, region: String?, cliPath: String) async throws {
        stopCalls += 1
    }
}

private actor ScriptedReachability: ReachabilityChecking {
    private let results: [Bool]
    private var index = 0

    init(results: [Bool]) {
        self.results = results
    }

    func isTCPReachable(host: String, port: UInt16, timeout: TimeInterval) async -> Bool {
        guard !results.isEmpty else { return false }
        let idx = min(index, results.count - 1)
        index += 1
        return results[idx]
    }
}

private struct StubSSHExecutor: SSHExecuting {
    let result: SSHExecResult

    init(result: SSHExecResult = SSHExecResult(exitCode: 0, stdout: "", stderr: "", elapsedSeconds: 0.1)) {
        self.result = result
    }

    func execute(target: EC2Target, resolvedHost: String, remoteCommand: [String], timeout: TimeInterval) async throws -> SSHExecResult {
        result
    }
}

private final class SteppingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private let step: TimeInterval

    init(start: Date = Date(timeIntervalSince1970: 1_700_000_000), step: TimeInterval) {
        self.current = start
        self.step = step
    }

    func tick() -> Date {
        lock.lock()
        defer { lock.unlock() }
        let value = current
        current = current.addingTimeInterval(step)
        return value
    }
}
