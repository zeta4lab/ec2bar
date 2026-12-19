import Foundation
import XCTest
@testable import EC2BarCLICore
@testable import EC2BarCore

final class EC2BarCostTests: XCTestCase {
    private func parseJSONObject(_ text: String) throws -> [String: Any] {
        let obj = try JSONSerialization.jsonObject(with: Data(text.utf8))
        return try XCTUnwrap(obj as? [String: Any])
    }

    func testLaunchTimeParsingAndDerivedRegion() throws {
        let json = """
        {
          "Reservations": [
            {
              "Instances": [
                {
                  "InstanceId": "i-cost1",
                  "State": { "Name": "running" },
                  "InstanceType": "t4g.medium",
                  "Placement": { "AvailabilityZone": "ap-northeast-2a" },
                  "LaunchTime": "2026-12-19T01:00:00+00:00"
                }
              ]
            }
          ]
        }
        """

        let snaps = try AWSClient.parseDescribeInstancesJSON(Data(json.utf8))
        XCTAssertEqual(snaps.count, 1)
        XCTAssertEqual(snaps[0].derivedRegion, "ap-northeast-2")
        XCTAssertNotNil(snaps[0].launchTime)

        let quote = HourlyPriceQuote(instanceType: "t4g.medium", region: "ap-northeast-2", hourlyRateUSD: 0.04, source: .awsPricingAPI)
        let now = try XCTUnwrap(snaps[0].launchTime).addingTimeInterval(3600 * 2.5) // 2h 30m
        let est = CostEstimate.make(snapshot: snaps[0], quote: quote, now: now)
        XCTAssertEqual(est.uptimeSeconds ?? 0, 9000, accuracy: 0.1)
        XCTAssertEqual(est.sessionEstimatedUSD ?? 0, 0.10, accuracy: 0.0001)
        XCTAssertEqual(est.formattedUptime, "2h 30m")
        XCTAssertEqual(est.monthly24x7USD, 29.2, accuracy: 0.01)
    }

    func testPricingGetProductsJSONParsingAndFallback() {
        let innerProduct = """
        {
          "terms": {
            "OnDemand": {
              "SKU.JRTCKXETXF": {
                "priceDimensions": {
                  "SKU.JRTCKXETXF.6YS6EN2CT7": {
                    "pricePerUnit": { "USD": "0.0384000000" }
                  }
                }
              }
            }
          }
        }
        """
        let wrappedObj: [String: Any] = ["PriceList": [innerProduct]]
        let data = try! JSONSerialization.data(withJSONObject: wrappedObj)

        let parsed = PricingService.parsePricingGetProductsJSON(data)
        XCTAssertEqual(parsed ?? 0, 0.0384, accuracy: 0.00001)

        let fallback = PricingService.fallbackHourlyRateUSD(instanceType: "t4g.medium", region: "ap-northeast-2")
        XCTAssertNotNil(fallback)
        XCTAssertGreaterThan(fallback ?? 0, 0.03)

        let c8gFallback = PricingService.fallbackHourlyRateUSD(instanceType: "c8g.4xlarge", region: "ap-northeast-2")
        XCTAssertNotNil(c8gFallback)
        XCTAssertGreaterThan(c8gFallback ?? 0, 0.65)
    }

    func testCostPeriodDateRanges() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let ref = cal.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 12))!

        let mtd = CostPeriod.mtd.dateRange(referenceDate: ref)
        XCTAssertEqual(mtd.start, "2026-12-01")
        XCTAssertEqual(mtd.end, "2026-12-20")

        let last7 = CostPeriod.last7d.dateRange(referenceDate: ref)
        XCTAssertEqual(last7.start, "2026-12-13")
        XCTAssertEqual(last7.end, "2026-12-20")
    }

    func testCostExplorerJSONParsing() throws {
        let json = """
        {
          "ResultsByTime": [
            {
              "Groups": [
                {
                  "Keys": ["Amazon Elastic Compute Cloud - Compute"],
                  "Metrics": { "UnblendedCost": { "Amount": "12.3456", "Unit": "USD" } }
                },
                {
                  "Keys": ["EC2 - Other"],
                  "Metrics": { "UnblendedCost": { "Amount": "3.2100", "Unit": "USD" } }
                },
                {
                  "Keys": ["Tax"],
                  "Metrics": { "UnblendedCost": { "Amount": "0.0000001", "Unit": "USD" } }
                }
              ]
            }
          ]
        }
        """

        let report = try CostExplorerService.parseCostAndUsageJSON(
            Data(json.utf8),
            profile: "dev-box",
            period: .mtd,
            groupBy: .service,
            startDate: "2026-12-01",
            endDate: "2026-12-20"
        )
        XCTAssertEqual(report.totalUSD, 15.5556, accuracy: 0.0001)
        XCTAssertEqual(report.breakdown.count, 2)
        XCTAssertEqual(report.breakdown[0].key, "Amazon Elastic Compute Cloud - Compute")
        XCTAssertEqual(report.breakdown[1].key, "EC2 - Other")
    }

    func testCLIEstimateAndCostCommands() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ec2bar-cost-cli-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let configURL = tempDir.appendingPathComponent("config.json")

        let target = EC2Target(
            name: "dev-box",
            instanceID: "i-z4",
            awsProfile: "dev-box",
            sshHostMode: .manual,
            sshHost: "dev-box"
        )
        try ConfigStore(fileURL: configURL).save(AppSettings(targets: [target]))

        let launch = Date(timeIntervalSince1970: 1_700_000_000)
        let now = launch.addingTimeInterval(7200) // 2 hours
        let snap = InstanceSnapshot(
            instanceID: "i-z4",
            name: "dev-box",
            state: .running,
            instanceType: "t4g.medium",
            availabilityZone: "ap-northeast-2a",
            launchTime: launch
        )

        let mockEC2 = StubCostEC2Service(snapshots: ["i-z4": snap])
        let mockPricing = StubPricingProvider(rate: 0.04)
        let mockCE = StubCostExplorer(report: CostReport(
            profile: "dev-box",
            period: .mtd,
            groupBy: .service,
            startDate: "2026-12-01",
            endDate: "2026-12-20",
            totalUSD: 14.50,
            breakdown: [CostBreakdownItem(key: "EC2 - Compute", amountUSD: 14.50)],
            cached: true
        ))

        let estIO = BufferCLIIO()
        let app = CLIApp(
            ec2Service: mockEC2,
            reachability: AlwaysReachable(),
            pricing: mockPricing,
            costExplorer: mockCE,
            cliResolver: { _ in "/mock/aws" },
            io: estIO,
            now: { now }
        )

        let estCode = await app.run(arguments: ["estimate", "--json", "--config", configURL.path])
        XCTAssertEqual(estCode, .ok)
        let estJSON = try parseJSONObject(estIO.stdout)
        let estData = try XCTUnwrap(estJSON["data"] as? [String: Any])
        XCTAssertEqual(estData["runningHourlyBurnRateUSD"] as? Double ?? 0, 0.04, accuracy: 0.0001)
        XCTAssertEqual(estData["runningSessionTotalUSD"] as? Double ?? 0, 0.08, accuracy: 0.0001)

        let costIO = BufferCLIIO()
        let costApp = CLIApp(
            ec2Service: mockEC2,
            reachability: AlwaysReachable(),
            pricing: mockPricing,
            costExplorer: mockCE,
            cliResolver: { _ in "/mock/aws" },
            io: costIO,
            now: { now }
        )

        let costCode = await costApp.run(arguments: ["cost", "--period", "mtd", "--json", "--config", configURL.path])
        XCTAssertEqual(costCode, .ok)
        let capturedProfile = await mockCE.lastProfile
        XCTAssertEqual(capturedProfile, "dev-box", "Single configured profile should be auto-selected for 'ec2bar cost'")
        let costJSON = try parseJSONObject(costIO.stdout)
        let costData = try XCTUnwrap(costJSON["data"] as? [String: Any])
        XCTAssertEqual(costData["totalUSD"] as? Double ?? 0, 14.50, accuracy: 0.001)
        XCTAssertEqual(costData["cached"] as? Bool, true)
    }
}

private struct StubCostEC2Service: EC2Service {
    let snapshots: [String: InstanceSnapshot]

    func describeInstances(instanceIDs: [String], profile: String?, region: String?, cliPath: String) async throws -> [String: InstanceSnapshot] {
        snapshots
    }

    func listInstances(profile: String?, region: String?, cliPath: String) async throws -> [InstanceSnapshot] {
        Array(snapshots.values)
    }

    func startInstance(instanceID: String, profile: String?, region: String?, cliPath: String) async throws {}
    func stopInstance(instanceID: String, profile: String?, region: String?, cliPath: String) async throws {}
}

private struct StubPricingProvider: PricingProviding {
    let rate: Double

    func hourlyPrice(instanceType: String, region: String, profile: String?, cliPath: String?, allowNetworkLookup: Bool) async -> HourlyPriceQuote? {
        HourlyPriceQuote(instanceType: instanceType, region: region, hourlyRateUSD: rate, source: .awsPricingAPI)
    }
}

private actor StubCostExplorer: CostExploring {
    let report: CostReport
    private(set) var lastProfile: String?

    init(report: CostReport) {
        self.report = report
    }

    func fetchCost(profile: String?, period: CostPeriod, groupBy: CostGroupBy, cliPath: String, forceRefresh: Bool) async throws -> CostReport {
        lastProfile = profile
        return report
    }
}

private struct AlwaysReachable: ReachabilityChecking {
    func isTCPReachable(host: String, port: UInt16, timeout: TimeInterval) async -> Bool { true }
}
