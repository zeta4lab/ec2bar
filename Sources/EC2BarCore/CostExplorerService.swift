import Foundation

public enum CostPeriod: String, Sendable, Codable, CaseIterable, Equatable {
    case mtd
    case last7d = "7d"
    case last30d = "30d"

    public var label: String {
        switch self {
        case .mtd: "이번 달 누적 (MTD)"
        case .last7d: "최근 7일"
        case .last30d: "최근 30일"
        }
    }

    /// Returns (start, end) in YYYY-MM-DD (UTC), where `end` is exclusive per AWS Cost Explorer API.
    public func dateRange(referenceDate: Date = Date()) -> (start: String, end: String) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt

        let startOfToday = calendar.startOfDay(for: referenceDate)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? startOfToday

        let startDate: Date
        switch self {
        case .mtd:
            let comps = calendar.dateComponents([.year, .month], from: startOfToday)
            startDate = calendar.date(from: comps) ?? startOfToday
        case .last7d:
            startDate = calendar.date(byAdding: .day, value: -6, to: startOfToday) ?? startOfToday
        case .last30d:
            startDate = calendar.date(byAdding: .day, value: -29, to: startOfToday) ?? startOfToday
        }

        return (Self.formatYYYYMMDD(startDate), Self.formatYYYYMMDD(tomorrow))
    }

    private static func formatYYYYMMDD(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

public enum CostGroupBy: String, Sendable, Codable, CaseIterable, Equatable {
    case service
    case none
}

public struct CostBreakdownItem: Sendable, Codable, Equatable {
    public let key: String
    public let amountUSD: Double

    public init(key: String, amountUSD: Double) {
        self.key = key
        self.amountUSD = amountUSD
    }
}

public struct CostReport: Sendable, Codable, Equatable {
    public let profile: String
    public let period: CostPeriod
    public let groupBy: CostGroupBy
    public let startDate: String
    public let endDate: String
    public let currency: String
    public let totalUSD: Double
    public let breakdown: [CostBreakdownItem]
    public let fetchedAt: Date
    public let cached: Bool

    public init(
        profile: String,
        period: CostPeriod,
        groupBy: CostGroupBy,
        startDate: String,
        endDate: String,
        currency: String = "USD",
        totalUSD: Double,
        breakdown: [CostBreakdownItem],
        fetchedAt: Date = Date(),
        cached: Bool = false
    ) {
        self.profile = profile
        self.period = period
        self.groupBy = groupBy
        self.startDate = startDate
        self.endDate = endDate
        self.currency = currency
        self.totalUSD = totalUSD
        self.breakdown = breakdown
        self.fetchedAt = fetchedAt
        self.cached = cached
    }

    public func withCachedFlag(_ isCached: Bool) -> CostReport {
        CostReport(
            profile: profile,
            period: period,
            groupBy: groupBy,
            startDate: startDate,
            endDate: endDate,
            currency: currency,
            totalUSD: totalUSD,
            breakdown: breakdown,
            fetchedAt: fetchedAt,
            cached: isCached
        )
    }
}

public protocol CostExploring: Sendable {
    func fetchCost(
        profile: String?,
        period: CostPeriod,
        groupBy: CostGroupBy,
        cliPath: String,
        forceRefresh: Bool
    ) async throws -> CostReport
}

/// On-demand AWS Cost Explorer client with local TTL caching to avoid repeated $0.01/request charges.
public actor CostExplorerService: CostExploring {
    private struct CacheFile: Codable {
        var reports: [String: CostReport]
    }

    public let cacheURL: URL
    public let cacheTTL: TimeInterval
    public let timeout: TimeInterval
    private let now: @Sendable () -> Date
    private var memoryCache: [String: CostReport]

    public init(
        cacheURL: URL? = nil,
        cacheTTL: TimeInterval = 6 * 3600,
        timeout: TimeInterval = 25,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        if let cacheURL {
            self.cacheURL = cacheURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.cacheURL = base
                .appendingPathComponent("ec2bar", isDirectory: true)
                .appendingPathComponent("cost-cache.json")
        }
        self.cacheTTL = cacheTTL
        self.timeout = timeout
        self.now = now
        self.memoryCache = Self.loadCache(from: self.cacheURL)
    }

    public func fetchCost(
        profile: String?,
        period: CostPeriod = .mtd,
        groupBy: CostGroupBy = .service,
        cliPath: String,
        forceRefresh: Bool = false
    ) async throws -> CostReport {
        let normalizedProfile = profile?.trimmingCharacters(in: .whitespacesAndNewlines)
        let profileName = (normalizedProfile?.isEmpty == false) ? normalizedProfile! : "default"
        let currentNow = now()
        let range = period.dateRange(referenceDate: currentNow)
        let cacheKey = "\(profileName)|\(period.rawValue)|\(groupBy.rawValue)|\(range.start)|\(range.end)"

        if !forceRefresh,
           let cached = memoryCache[cacheKey],
           currentNow.timeIntervalSince(cached.fetchedAt) < cacheTTL {
            return cached.withCachedFlag(true)
        }

        // AWS Cost Explorer endpoint is global in us-east-1.
        let granularity = (period == .mtd) ? "MONTHLY" : "DAILY"
        var args = [
            "ce", "get-cost-and-usage",
            "--region", "us-east-1",
            "--time-period", "Start=\(range.start),End=\(range.end)",
            "--granularity", granularity,
            "--metrics", "UnblendedCost",
            "--output", "json",
            "--no-cli-pager",
        ]
        if groupBy == .service {
            args.append(contentsOf: ["--group-by", "Type=DIMENSION,Key=SERVICE"])
        }
        if let normalizedProfile, !normalizedProfile.isEmpty {
            args.append(contentsOf: ["--profile", normalizedProfile])
        }

        let output = try await ProcessRunner.runCapturingOutput(
            executablePath: cliPath,
            arguments: args,
            timeout: timeout
        )
        guard output.exitCode == 0 else {
            let errText = String(decoding: output.stderr, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw AWSError.commandFailed(exitCode: output.exitCode, message: errText)
        }

        let report = try Self.parseCostAndUsageJSON(
            output.stdout,
            profile: profileName,
            period: period,
            groupBy: groupBy,
            startDate: range.start,
            endDate: range.end,
            fetchedAt: currentNow
        )

        memoryCache[cacheKey] = report
        Self.saveCache(memoryCache, to: cacheURL)
        return report
    }

    public static func parseCostAndUsageJSON(
        _ data: Data,
        profile: String,
        period: CostPeriod,
        groupBy: CostGroupBy,
        startDate: String,
        endDate: String,
        fetchedAt: Date = Date()
    ) throws -> CostReport {
        struct Response: Decodable {
            struct Metric: Decodable {
                let Amount: String?
                let Unit: String?
            }
            struct Group: Decodable {
                let Keys: [String]?
                let Metrics: [String: Metric]?
            }
            struct ResultByTime: Decodable {
                let Total: [String: Metric]?
                let Groups: [Group]?
            }
            let ResultsByTime: [ResultByTime]?
        }

        let decoded: Response
        do {
            decoded = try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw AWSError.parseFailed(error.localizedDescription)
        }

        var currency = "USD"
        var total: Double = 0
        var byKey: [String: Double] = [:]

        for bucket in decoded.ResultsByTime ?? [] {
            if let groups = bucket.Groups, !groups.isEmpty {
                for group in groups {
                    let key = group.Keys?.first ?? "Other"
                    if let metric = group.Metrics?["UnblendedCost"] {
                        if let unit = metric.Unit, !unit.isEmpty { currency = unit }
                        let amount = Double(metric.Amount ?? "0") ?? 0
                        byKey[key, default: 0] += amount
                        total += amount
                    }
                }
            } else if let metric = bucket.Total?["UnblendedCost"] {
                if let unit = metric.Unit, !unit.isEmpty { currency = unit }
                total += Double(metric.Amount ?? "0") ?? 0
            }
        }

        let breakdown = byKey
            .map { CostBreakdownItem(key: $0.key, amountUSD: ($0.value * 10000).rounded() / 10000) }
            .filter { abs($0.amountUSD) >= 0.0001 }
            .sorted { $0.amountUSD > $1.amountUSD }

        return CostReport(
            profile: profile,
            period: period,
            groupBy: groupBy,
            startDate: startDate,
            endDate: endDate,
            currency: currency,
            totalUSD: (total * 10000).rounded() / 10000,
            breakdown: breakdown,
            fetchedAt: fetchedAt,
            cached: false
        )
    }

    private static func loadCache(from url: URL) -> [String: CostReport] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(CacheFile.self, from: data) else {
            return [:]
        }
        return decoded.reports
    }

    private static func saveCache(_ reports: [String: CostReport], to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(CacheFile(reports: reports)) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
