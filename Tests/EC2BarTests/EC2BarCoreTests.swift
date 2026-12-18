import Foundation
import XCTest
@testable import EC2BarCore

final class EC2BarCoreTests: XCTestCase {
    func testConfigStoreRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ec2bar-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("config.json")
        let store = ConfigStore(fileURL: fileURL)

        // Missing file returns default empty settings.
        let initial = try store.load()
        XCTAssertEqual(initial, AppSettings())

        let target = EC2Target(
            name: "dev-box",
            instanceID: "i-0123456789abcdef0",
            awsProfile: "dev",
            region: "ap-northeast-2",
            sshHostMode: .manual,
            sshHost: "dev-box",
            sshUser: "ubuntu",
            sshPort: 2222,
            checkSSHReachability: true,
            enabled: true
        )
        let saved = AppSettings(awsCLIPath: "/opt/homebrew/bin/aws", targets: [target])
        try store.save(saved)

        let loaded = try store.load()
        XCTAssertEqual(loaded, saved)
    }

    func testAWSProfileDiscoveryMergesConfigAndCredentials() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ec2bar-aws-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let configURL = tempDir.appendingPathComponent("config")
        let credURL = tempDir.appendingPathComponent("credentials")

        let configContent = """
        # comment
        [default]
        region = us-west-2

        [profile prod]
        region = ap-northeast-2
        output = json

        [sso-session corp]
        sso_region = us-east-1
        """

        let credContent = """
        [default]
        aws_access_key_id = TEST

        [staging]
        aws_access_key_id = TEST2
        region = eu-west-1
        """

        try configContent.write(to: configURL, atomically: true, encoding: .utf8)
        try credContent.write(to: credURL, atomically: true, encoding: .utf8)

        let profiles = AWSProfileDiscovery.discover(configURL: configURL, credentialsURL: credURL)
        XCTAssertEqual(
            profiles,
            [
                AWSProfileInfo(name: "default", region: "us-west-2"),
                AWSProfileInfo(name: "prod", region: "ap-northeast-2"),
                AWSProfileInfo(name: "staging", region: "eu-west-1"),
            ]
        )
    }

    func testAWSCLIResolver() {
        let resolvedPreferred = AWSCLIResolver.resolve(
            preferredPath: "/custom/aws",
            searchPaths: ["/opt/homebrew/bin/aws"],
            isExecutable: { $0 == "/custom/aws" }
        )
        XCTAssertEqual(resolvedPreferred, "/custom/aws")

        let missingPreferred = AWSCLIResolver.resolve(
            preferredPath: "/missing/aws",
            searchPaths: ["/opt/homebrew/bin/aws"],
            isExecutable: { $0 == "/opt/homebrew/bin/aws" }
        )
        XCTAssertNil(missingPreferred)

        let autoDetected = AWSCLIResolver.resolve(
            preferredPath: "",
            searchPaths: ["/opt/homebrew/bin/aws", "/usr/local/bin/aws"],
            isExecutable: { $0 == "/usr/local/bin/aws" }
        )
        XCTAssertEqual(autoDetected, "/usr/local/bin/aws")
    }

    func testParseDescribeInstancesJSON() throws {
        let json = """
        {
          "Reservations": [
            {
              "Instances": [
                {
                  "InstanceId": "i-aaa",
                  "State": { "Name": "running" },
                  "InstanceType": "t3.medium",
                  "PublicIpAddress": "1.2.3.4",
                  "PrivateIpAddress": "10.0.0.10",
                  "Placement": { "AvailabilityZone": "ap-northeast-2a" },
                  "Tags": [
                    { "Key": "Env", "Value": "prod" },
                    { "Key": "Name", "Value": "web-01" }
                  ]
                },
                {
                  "InstanceId": "i-bbb",
                  "State": { "Name": "stopped" },
                  "InstanceType": "t4g.small",
                  "PrivateIpAddress": "10.0.0.11"
                }
              ]
            }
          ]
        }
        """

        let snapshots = try AWSClient.parseDescribeInstancesJSON(Data(json.utf8))
        XCTAssertEqual(snapshots.count, 2)
        XCTAssertEqual(snapshots[0].instanceID, "i-aaa")
        XCTAssertEqual(snapshots[0].name, "web-01")
        XCTAssertEqual(snapshots[0].state, .running)
        XCTAssertEqual(snapshots[0].publicIP, "1.2.3.4")
        XCTAssertEqual(snapshots[0].availabilityZone, "ap-northeast-2a")

        XCTAssertEqual(snapshots[1].instanceID, "i-bbb")
        XCTAssertNil(snapshots[1].name)
        XCTAssertEqual(snapshots[1].state, .stopped)
        XCTAssertNil(snapshots[1].publicIP)
    }

    func testTargetSSHCommandFormatting() {
        let simple = EC2Target(name: "box", instanceID: "i-1", sshHostMode: .manual, sshHost: "my-box")
        XCTAssertEqual(simple.sshCommand(resolvedHost: "my-box"), "ssh my-box")

        let custom = EC2Target(
            name: "box",
            instanceID: "i-1",
            sshHostMode: .publicIP,
            sshUser: "ubuntu",
            sshPort: 2222
        )
        XCTAssertEqual(custom.sshCommand(resolvedHost: "203.0.113.10"), "ssh -p 2222 ubuntu@203.0.113.10")
        XCTAssertEqual(custom.resolvedSSHHost(publicIP: "203.0.113.10", privateIP: "10.0.0.5"), "203.0.113.10")

        let unsafeHost = EC2Target(name: "box", instanceID: "i-1", sshHostMode: .manual, sshHost: "a;rm -rf /")
        XCTAssertEqual(unsafeHost.sshCommand(resolvedHost: "a;rm -rf /"), "ssh 'a;rm -rf /'")
    }

    @MainActor
    func testMonitorBatchesByProfileAndRegionAndUpdatesMenuBar() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ec2bar-mon-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ConfigStore(fileURL: tempDir.appendingPathComponent("config.json"))
        let t1 = EC2Target(name: "web", instanceID: "i-111", awsProfile: "prod", region: "ap-northeast-2", sshHostMode: .publicIP)
        let t2 = EC2Target(name: "worker", instanceID: "i-222", awsProfile: "prod", region: "ap-northeast-2", sshHostMode: .privateIP)
        try store.save(AppSettings(targets: [t1, t2]))

        let mockEC2 = MockEC2Service(snapshots: [
            "i-111": InstanceSnapshot(instanceID: "i-111", name: "web", state: .running, publicIP: "1.2.3.4", privateIP: "10.0.0.1"),
            "i-222": InstanceSnapshot(instanceID: "i-222", name: "worker", state: .stopped, privateIP: "10.0.0.2"),
        ])
        let mockReach = MockReachability(reachableHosts: ["1.2.3.4"])

        let monitor = InstanceMonitor(
            store: store,
            ec2Service: mockEC2,
            reachability: mockReach,
            cliResolver: { _ in "/mock/aws" },
            autoStart: false
        )

        await monitor.refreshAll()

        let describeCount = await mockEC2.describeCallCount
        XCTAssertEqual(describeCount, 1, "Same profile & region should be batched into a single describe-instances call")
        XCTAssertEqual(monitor.runtime(for: t1).state, .running)
        XCTAssertTrue(monitor.runtime(for: t1).reachable)
        XCTAssertEqual(monitor.runtime(for: t2).state, .stopped)
        XCTAssertEqual(monitor.menuBarTitle, "🟢 1/2")
        XCTAssertEqual(monitor.pollInterval(), 60)
    }

    @MainActor
    func testStartPerformsSingleRefreshAndTransitionsPollInterval() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ec2bar-start-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ConfigStore(fileURL: tempDir.appendingPathComponent("config.json"))
        let target = EC2Target(name: "dev", instanceID: "i-999", sshHostMode: .manual, sshHost: "dev")
        try store.save(AppSettings(targets: [target]))

        let mockEC2 = MockEC2Service(snapshots: [
            "i-999": InstanceSnapshot(instanceID: "i-999", name: "dev", state: .stopped),
        ])
        let mockReach = MockReachability(reachableHosts: [])

        let monitor = InstanceMonitor(
            store: store,
            ec2Service: mockEC2,
            reachability: mockReach,
            cliResolver: { _ in "/mock/aws" },
            autoStart: false
        )

        await monitor.start(targetID: target.id)
        monitor.stopLoop()

        let describeCount = await mockEC2.describeCallCount
        XCTAssertEqual(describeCount, 1, "start() should refresh once without triggering a duplicate immediate loop refresh")
        XCTAssertEqual(monitor.runtime(for: target).state, .pending)
        XCTAssertEqual(monitor.pollInterval(), 5)
        XCTAssertEqual(monitor.menuBarTitle, "🟡 dev")
    }
}

private actor MockEC2Service: EC2Service {
    var snapshots: [String: InstanceSnapshot]
    private(set) var describeCallCount = 0

    init(snapshots: [String: InstanceSnapshot]) {
        self.snapshots = snapshots
    }

    func describeInstances(
        instanceIDs: [String],
        profile: String?,
        region: String?,
        cliPath: String
    ) async throws -> [String: InstanceSnapshot] {
        describeCallCount += 1
        var out: [String: InstanceSnapshot] = [:]
        for id in instanceIDs {
            if let snap = snapshots[id] {
                out[id] = snap
            }
        }
        return out
    }

    func listInstances(
        profile: String?,
        region: String?,
        cliPath: String
    ) async throws -> [InstanceSnapshot] {
        Array(snapshots.values)
    }

    func startInstance(instanceID: String, profile: String?, region: String?, cliPath: String) async throws {
        if let existing = snapshots[instanceID] {
            snapshots[instanceID] = InstanceSnapshot(
                instanceID: existing.instanceID,
                name: existing.name,
                state: .pending,
                instanceType: existing.instanceType,
                publicIP: existing.publicIP,
                privateIP: existing.privateIP,
                availabilityZone: existing.availabilityZone
            )
        }
    }

    func stopInstance(instanceID: String, profile: String?, region: String?, cliPath: String) async throws {
        if let existing = snapshots[instanceID] {
            snapshots[instanceID] = InstanceSnapshot(
                instanceID: existing.instanceID,
                name: existing.name,
                state: .stopping,
                instanceType: existing.instanceType,
                publicIP: existing.publicIP,
                privateIP: existing.privateIP,
                availabilityZone: existing.availabilityZone
            )
        }
    }
}

private struct MockReachability: ReachabilityChecking {
    let reachableHosts: Set<String>

    func isTCPReachable(host: String, port: UInt16, timeout: TimeInterval) async -> Bool {
        reachableHosts.contains(host)
    }
}
