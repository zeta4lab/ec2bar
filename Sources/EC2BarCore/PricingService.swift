import Foundation

public enum PriceSource: String, Sendable, Codable, Equatable {
    case awsPricingAPI = "aws-pricing-api"
    case fallbackTable = "fallback-table"
}

public struct HourlyPriceQuote: Sendable, Codable, Equatable {
    public let instanceType: String
    public let region: String
    public let hourlyRateUSD: Double
    public let source: PriceSource
    public let fetchedAt: Date

    public init(
        instanceType: String,
        region: String,
        hourlyRateUSD: Double,
        source: PriceSource,
        fetchedAt: Date = Date()
    ) {
        self.instanceType = instanceType
        self.region = region
        self.hourlyRateUSD = hourlyRateUSD
        self.source = source
        self.fetchedAt = fetchedAt
    }
}

public struct CostEstimate: Sendable, Codable, Equatable {
    public let instanceType: String
    public let region: String
    public let hourlyRateUSD: Double
    public let rateSource: PriceSource
    public let uptimeSeconds: Double?
    public let sessionEstimatedUSD: Double?
    public let monthly24x7USD: Double
    public let monthlyWorkday8hUSD: Double

    public init(
        instanceType: String,
        region: String,
        hourlyRateUSD: Double,
        rateSource: PriceSource,
        uptimeSeconds: Double?,
        sessionEstimatedUSD: Double?,
        monthly24x7USD: Double,
        monthlyWorkday8hUSD: Double
    ) {
        self.instanceType = instanceType
        self.region = region
        self.hourlyRateUSD = hourlyRateUSD
        self.rateSource = rateSource
        self.uptimeSeconds = uptimeSeconds
        self.sessionEstimatedUSD = sessionEstimatedUSD
        self.monthly24x7USD = monthly24x7USD
        self.monthlyWorkday8hUSD = monthlyWorkday8hUSD
    }

    public static func make(
        snapshot: InstanceSnapshot,
        quote: HourlyPriceQuote,
        now: Date = Date()
    ) -> CostEstimate {
        let uptime: Double?
        let sessionCost: Double?
        if snapshot.state == .running, let launchTime = snapshot.launchTime {
            let seconds = max(0, now.timeIntervalSince(launchTime))
            uptime = seconds
            sessionCost = (seconds / 3600.0) * quote.hourlyRateUSD
        } else {
            uptime = nil
            sessionCost = nil
        }

        return CostEstimate(
            instanceType: quote.instanceType,
            region: quote.region,
            hourlyRateUSD: quote.hourlyRateUSD,
            rateSource: quote.source,
            uptimeSeconds: uptime,
            sessionEstimatedUSD: sessionCost,
            monthly24x7USD: quote.hourlyRateUSD * 730.0,
            monthlyWorkday8hUSD: quote.hourlyRateUSD * 176.0
        )
    }

    public var formattedHourlyRate: String {
        String(format: "$%.4f/hr", hourlyRateUSD)
    }

    public var formattedSessionCost: String? {
        guard let sessionEstimatedUSD else { return nil }
        if sessionEstimatedUSD < 0.01 {
            return String(format: "~$%.4f", sessionEstimatedUSD)
        }
        return String(format: "~$%.2f", sessionEstimatedUSD)
    }

    public var formattedUptime: String? {
        guard let uptimeSeconds else { return nil }
        return Self.formatDuration(uptimeSeconds)
    }

    public static func formatDuration(_ seconds: Double) -> String {
        let totalMinutes = max(0, Int(seconds / 60))
        let days = totalMinutes / (24 * 60)
        let hours = (totalMinutes % (24 * 60)) / 60
        let minutes = totalMinutes % 60
        if days > 0 {
            return "\(days)d \(hours)h"
        }
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes)m"
    }
}

public protocol PricingProviding: Sendable {
    func hourlyPrice(
        instanceType: String,
        region: String,
        profile: String?,
        cliPath: String?,
        allowNetworkLookup: Bool
    ) async -> HourlyPriceQuote?
}

public actor PricingService: PricingProviding {
    private struct CacheFile: Codable {
        var quotes: [String: HourlyPriceQuote]
    }

    public let cacheURL: URL
    public let ttl: TimeInterval
    private var memoryCache: [String: HourlyPriceQuote]
    private var failedRemoteKeys: Set<String> = []

    public init(cacheURL: URL? = nil, ttl: TimeInterval = 30 * 24 * 3600) {
        if let cacheURL {
            self.cacheURL = cacheURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.cacheURL = base
                .appendingPathComponent("ec2bar", isDirectory: true)
                .appendingPathComponent("pricing-cache.json")
        }
        self.ttl = ttl
        self.memoryCache = Self.loadCache(from: self.cacheURL)
    }

    public func hourlyPrice(
        instanceType: String,
        region: String,
        profile: String?,
        cliPath: String?,
        allowNetworkLookup: Bool = true
    ) async -> HourlyPriceQuote? {
        let key = "\(region)|\(instanceType)"
        let now = Date()

        if let cached = memoryCache[key], now.timeIntervalSince(cached.fetchedAt) < ttl {
            return cached
        }

        if allowNetworkLookup, let cliPath, !failedRemoteKeys.contains(key) {
            if let fetched = await fetchFromAWSPricingAPI(
                instanceType: instanceType,
                region: region,
                profile: profile,
                cliPath: cliPath
            ) {
                memoryCache[key] = fetched
                Self.saveCache(memoryCache, to: cacheURL)
                return fetched
            } else {
                // Avoid hammering aws pricing on every poll if IAM lacks pricing:GetProducts.
                failedRemoteKeys.insert(key)
            }
        }

        if let fallbackRate = Self.fallbackHourlyRateUSD(instanceType: instanceType, region: region) {
            return HourlyPriceQuote(
                instanceType: instanceType,
                region: region,
                hourlyRateUSD: fallbackRate,
                source: .fallbackTable,
                fetchedAt: now
            )
        }

        return nil
    }

    private func fetchFromAWSPricingAPI(
        instanceType: String,
        region: String,
        profile: String?,
        cliPath: String
    ) async -> HourlyPriceQuote? {
        var args = [
            "pricing", "get-products",
            "--region", "us-east-1",
            "--service-code", "AmazonEC2",
            "--max-results", "5",
            "--filters",
            "Type=TERM_MATCH,Field=instanceType,Value=\(instanceType)",
            "Type=TERM_MATCH,Field=regionCode,Value=\(region)",
            "Type=TERM_MATCH,Field=operatingSystem,Value=Linux",
            "Type=TERM_MATCH,Field=tenancy,Value=Shared",
            "Type=TERM_MATCH,Field=preInstalledSw,Value=NA",
            "Type=TERM_MATCH,Field=capacitystatus,Value=Used",
            "--output", "json",
            "--no-cli-pager",
        ]
        if let profile, !profile.isEmpty {
            args.append(contentsOf: ["--profile", profile])
        }

        guard let output = try? await ProcessRunner.runCapturingOutput(
            executablePath: cliPath,
            arguments: args,
            timeout: 12
        ), output.exitCode == 0 else {
            return nil
        }

        guard let rate = Self.parsePricingGetProductsJSON(output.stdout) else {
            return nil
        }

        return HourlyPriceQuote(
            instanceType: instanceType,
            region: region,
            hourlyRateUSD: rate,
            source: .awsPricingAPI,
            fetchedAt: Date()
        )
    }

    public static func parsePricingGetProductsJSON(_ data: Data) -> Double? {
        struct Wrapper: Decodable {
            let PriceList: [String]?
        }
        guard let wrapper = try? JSONDecoder().decode(Wrapper.self, from: data),
              let entries = wrapper.PriceList else {
            return nil
        }

        for entry in entries {
            guard let entryData = entry.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: entryData) as? [String: Any],
                  let terms = obj["terms"] as? [String: Any],
                  let onDemand = terms["OnDemand"] as? [String: Any] else {
                continue
            }
            for termValue in onDemand.values {
                guard let termDict = termValue as? [String: Any],
                      let dimensions = termDict["priceDimensions"] as? [String: Any] else {
                    continue
                }
                for dimValue in dimensions.values {
                    guard let dimDict = dimValue as? [String: Any],
                          let pricePerUnit = dimDict["pricePerUnit"] as? [String: Any],
                          let usdStr = pricePerUnit["USD"] as? String,
                          let usd = Double(usdStr),
                          usd > 0 else {
                        continue
                    }
                    return usd
                }
            }
        }
        return nil
    }

    /// Reference Linux On-Demand USD/hr fallback rates (us-east-1 baseline scaled by size and region).
    public static func fallbackHourlyRateUSD(instanceType: String, region: String) -> Double? {
        let baseRate: Double
        if let exact = exactUSEast1Rates[instanceType] {
            baseRate = exact
        } else {
            let parts = instanceType.split(separator: ".", maxSplits: 1).map(String.init)
            guard parts.count == 2,
                  let mediumRate = familyMediumUSEast1Rates[parts[0]],
                  let factor = sizeMultipliers[parts[1]] else {
                return nil
            }
            baseRate = mediumRate * factor
        }
        let multiplier = regionMultipliers[region] ?? 1.14
        return (baseRate * multiplier * 10000).rounded() / 10000
    }

    /// Per-family us-east-1 Linux On-Demand USD/hr normalized to `.medium` (1 vCPU equivalent).
    private static let familyMediumUSEast1Rates: [String: Double] = [
        // Burstable
        "t4g": 0.0336, "t3": 0.0416, "t3a": 0.0376, "t2": 0.0464,
        // General purpose (Graviton & x86)
        "m6g": 0.0385, "m7g": 0.0408, "m8g": 0.0449,
        "m6i": 0.0480, "m6a": 0.0432, "m7i": 0.0504, "m7a": 0.0580,
        // Compute optimized (Graviton & x86)
        "c6g": 0.0340, "c7g": 0.0361, "c8g": 0.0398,
        "c6i": 0.0425, "c6a": 0.0383, "c7i": 0.0446, "c7a": 0.0513,
        // Memory optimized (Graviton & x86)
        "r6g": 0.0504, "r7g": 0.0536, "r8g": 0.0589,
        "r6i": 0.0630, "r6a": 0.0567, "r7i": 0.0662, "r7a": 0.0757,
        // Storage optimized
        "i4i": 0.0858, "i4g": 0.0772,
    ]

    private static let sizeMultipliers: [String: Double] = [
        "nano": 0.125,
        "micro": 0.25,
        "small": 0.5,
        "medium": 1,
        "large": 2,
        "xlarge": 4,
        "2xlarge": 8,
        "3xlarge": 12,
        "4xlarge": 16,
        "6xlarge": 24,
        "8xlarge": 32,
        "9xlarge": 36,
        "12xlarge": 48,
        "16xlarge": 64,
        "18xlarge": 72,
        "24xlarge": 96,
        "32xlarge": 128,
        "48xlarge": 192,
    ]

    /// Non-linear GPU families where exact per-size pricing is clearer.
    private static let exactUSEast1Rates: [String: Double] = [
        "g4dn.xlarge": 0.5260, "g4dn.2xlarge": 0.7520, "g4dn.4xlarge": 1.2040, "g4dn.8xlarge": 2.1760,
        "g5.xlarge": 1.0060, "g5.2xlarge": 1.2120, "g5.4xlarge": 1.6240, "g5.8xlarge": 2.4480,
        "g6.xlarge": 0.8048, "g6.2xlarge": 0.9776, "g6.4xlarge": 1.3232, "g6.8xlarge": 2.0144,
    ]

    private static let regionMultipliers: [String: Double] = [
        "us-east-1": 1.00, "us-east-2": 1.00, "us-west-2": 1.00,
        "us-west-1": 1.12,
        "eu-west-1": 1.08, "eu-central-1": 1.15, "eu-north-1": 1.02,
        "ap-northeast-2": 1.13, "ap-northeast-1": 1.22, "ap-southeast-1": 1.18, "ap-south-1": 1.06,
    ]

    private static func loadCache(from url: URL) -> [String: HourlyPriceQuote] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(CacheFile.self, from: data) else {
            return [:]
        }
        return decoded.quotes
    }

    private static func saveCache(_ quotes: [String: HourlyPriceQuote], to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(CacheFile(quotes: quotes)) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
