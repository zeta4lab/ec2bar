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

    /// Reference Linux On-Demand USD/hr fallback rates (us-east-1 baseline with light regional multiplier).
    public static func fallbackHourlyRateUSD(instanceType: String, region: String) -> Double? {
        guard let base = baseUSEast1Rates[instanceType] else { return nil }
        let multiplier = regionMultipliers[region] ?? 1.15
        return (base * multiplier * 10000).rounded() / 10000
    }

    private static let baseUSEast1Rates: [String: Double] = [
        // t4g (Graviton2)
        "t4g.nano": 0.0042, "t4g.micro": 0.0084, "t4g.small": 0.0168,
        "t4g.medium": 0.0336, "t4g.large": 0.0672, "t4g.xlarge": 0.1344, "t4g.2xlarge": 0.2688,
        // t3
        "t3.nano": 0.0052, "t3.micro": 0.0104, "t3.small": 0.0208,
        "t3.medium": 0.0416, "t3.large": 0.0832, "t3.xlarge": 0.1664, "t3.2xlarge": 0.3328,
        // t3a
        "t3a.nano": 0.0047, "t3a.micro": 0.0094, "t3a.small": 0.0188,
        "t3a.medium": 0.0376, "t3a.large": 0.0752, "t3a.xlarge": 0.1504, "t3a.2xlarge": 0.3008,
        // m6g / m7g / m6i
        "m6g.medium": 0.0385, "m6g.large": 0.0770, "m6g.xlarge": 0.1540, "m6g.2xlarge": 0.3080,
        "m7g.medium": 0.0408, "m7g.large": 0.0816, "m7g.xlarge": 0.1632, "m7g.2xlarge": 0.3264,
        "m6i.large": 0.0960, "m6i.xlarge": 0.1920, "m6i.2xlarge": 0.3840, "m6i.4xlarge": 0.7680,
        // c6g / c7g / c6i
        "c6g.medium": 0.0340, "c6g.large": 0.0680, "c6g.xlarge": 0.1360, "c6g.2xlarge": 0.2720,
        "c7g.medium": 0.0361, "c7g.large": 0.0725, "c7g.xlarge": 0.1450, "c7g.2xlarge": 0.2900,
        "c6i.large": 0.0850, "c6i.xlarge": 0.1700, "c6i.2xlarge": 0.3400,
        // r6g / r7g
        "r6g.medium": 0.0504, "r6g.large": 0.1008, "r6g.xlarge": 0.2016, "r6g.2xlarge": 0.4032,
        "r7g.medium": 0.0536, "r7g.large": 0.1071, "r7g.xlarge": 0.2142, "r7g.2xlarge": 0.4284,
        // GPU (g4dn / g5)
        "g4dn.xlarge": 0.5260, "g4dn.2xlarge": 0.7520, "g4dn.4xlarge": 1.2040,
        "g5.xlarge": 1.0060, "g5.2xlarge": 1.2120, "g5.4xlarge": 1.6240,
    ]

    private static let regionMultipliers: [String: Double] = [
        "us-east-1": 1.00, "us-east-2": 1.00, "us-west-2": 1.00,
        "us-west-1": 1.12,
        "eu-west-1": 1.08, "eu-central-1": 1.15, "eu-north-1": 1.02,
        "ap-northeast-2": 1.14, "ap-northeast-1": 1.22, "ap-southeast-1": 1.18, "ap-south-1": 1.06,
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
