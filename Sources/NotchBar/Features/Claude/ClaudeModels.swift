import Foundation

/// What Claude Code is doing right now, across all sessions.
enum ClaudeActivity: Equatable {
    case idle
    case working
    /// Waiting for you, for example to approve a tool.
    case waiting
}

/// One rate-limit window reported by Claude Code.
struct LimitWindow: Equatable, Identifiable {
    var key: String
    var label: String
    var percent: Double
    var resetsAt: Date?
    var id: String { key }
}

/// A dollar spend limit reported by Claude Code (`rate_limits.spend_limit`).
struct SpendWindow: Equatable {
    var usedUSD: Double?
    var limitUSD: Double?
    var percent: Double?
    /// "daily", "weekly" or "monthly".
    var period: String
    var resetsAt: Date?

    /// Dollars used, from the dollar figure or, failing that, the percentage of the limit.
    var spent: Double? {
        if let usedUSD { return usedUSD }
        guard let percent, let limitUSD else { return nil }
        return percent * limitUSD / 100
    }

    /// Unknown periods are treated as monthly.
    var spendPeriod: SpendPeriod { SpendPeriod(rawValue: period) ?? .monthly }
}

/// How long a spend limit lasts. Claude's periods follow UTC: a monthly limit resets at
/// midnight UTC on the 1st.
enum SpendPeriod: String, Codable {
    case daily, weekly, monthly

    var label: String {
        switch self {
        case .daily: return "Daily limit"
        case .weekly: return "Weekly limit"
        case .monthly: return "Monthly limit"
        }
    }

    static let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    /// The start of the period that ends at `reset`.
    func start(endingAt reset: Date) -> Date {
        let c = Self.utc
        switch self {
        case .daily: return c.date(byAdding: .day, value: -1, to: reset) ?? reset
        case .weekly: return c.date(byAdding: .day, value: -7, to: reset) ?? reset
        case .monthly: return c.date(byAdding: .month, value: -1, to: reset) ?? reset
        }
    }

    /// The end of the period that `reset` starts.
    func next(after reset: Date) -> Date {
        let c = Self.utc
        switch self {
        case .daily: return c.date(byAdding: .day, value: 1, to: reset) ?? reset
        case .weekly: return c.date(byAdding: .day, value: 7, to: reset) ?? reset
        case .monthly: return c.date(byAdding: .month, value: 1, to: reset) ?? reset
        }
    }

    /// When the period running at `date` resets, with no reading to go on: the next UTC
    /// midnight, the 1st of next month, or seven days on.
    func defaultReset(after date: Date) -> Date {
        let c = Self.utc
        switch self {
        case .daily: return c.date(byAdding: .day, value: 1, to: c.startOfDay(for: date)) ?? date
        case .weekly: return c.date(byAdding: .day, value: 7, to: c.startOfDay(for: date)) ?? date
        case .monthly:
            let month = c.date(from: c.dateComponents([.year, .month], from: date)) ?? date
            return c.date(byAdding: .month, value: 1, to: month) ?? date
        }
    }
}

/// Real limits reported by Claude Code to its status line.
struct RealLimits: Equatable {
    var session: LimitWindow?
    /// The overall weekly window first, then any per-model weekly windows.
    var weekly: [LimitWindow]
    /// Plans billed in dollars, such as a monthly spend limit.
    var spend: SpendWindow? = nil
    var updatedAt: Date
}

/// Which kind of limit the notch follows.
enum LimitPlan: String, CaseIterable, Identifiable {
    /// A spend limit once Claude reports one or you match one, otherwise the session.
    case auto
    /// Pro and Max: a five-hour session and weekly windows.
    case session
    /// Plans billed in dollars, such as a monthly spend limit.
    case spend
    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "Automatic"
        case .session: return "Five-Hour Session"
        case .spend: return "Spend Limit (Dollars)"
        }
    }
}

/// Dollar numbers typed in from Claude's usage page. What this Mac spends after `at` is added
/// on top, which also covers spend NotchBar can't see (Chat, other computers).
struct SpendMatch: Codable, Equatable {
    var usedUSD: Double
    var limitUSD: Double
    var period: SpendPeriod
    var resetsAt: Date
    var at: Date
}

/// Where the spend figure came from.
enum SpendSource: Equatable {
    /// Claude Code's own reading, plus this Mac's spend since it.
    case claudeCode(Date)
    /// Typed in, plus this Mac's spend since.
    case matched(Date)
    /// Only this Mac's transcripts, at list price.
    case estimate
}

/// The spend limit as the notch shows it.
struct SpendStatus: Equatable {
    var spent: Double
    var limit: Double?
    var period: SpendPeriod
    var periodStart: Date
    var resetsAt: Date
    var source: SpendSource

    var fraction: Double { limit.map { $0 > 0 ? min(1, spent / $0) : 0 } ?? 0 }
    /// How much of the period has gone by.
    func elapsed(at now: Date) -> Double {
        let total = resetsAt.timeIntervalSince(periodStart)
        return total > 0 ? min(1, max(0, now.timeIntervalSince(periodStart) / total)) : 0
    }
    var label: String { period.label }
}

struct ModelShare: Equatable, Identifiable {
    var name: String
    var tokens: Int
    var usd: Double = 0
    var id: String { name }
}

/// A real session reading matched against what the transcripts cost at that moment.
struct UsageCalibration: Codable, Equatable {
    var costPerPercent: Double
    var windowStart: Date
    var percent: Double
    var at: Date
    /// Typed in from Claude's usage page rather than read from the terminal.
    var manual: Bool
}

/// Usage reconstructed from Claude Code's local transcripts.
struct UsageSnapshot: Equatable {
    var sessionTokens = 0
    /// Tokens weighted by what they cost, which is what plan limits count.
    var sessionCost = 0.0
    var sessionMessages = 0
    var sessionStart: Date?
    var sessionEnd: Date?
    var todayTokens = 0
    var weekTokens = 0
    var peakSessionTokens = 0
    var models: [ModelShare] = []
    /// Twenty 15-minute buckets spanning the current five-hour window.
    var buckets: [Int] = Array(repeating: 0, count: 20)

    // Dollars at list price. Only filled in when the scan is asked for a spend period.
    var sessionUSD = 0.0
    var todayUSD = 0.0
    var weekUSD = 0.0
    /// This Mac's spend since the period started.
    var periodUSD = 0.0
    /// This Mac's spend since the last spend reading or match, which is added on top of it.
    var sinceAnchorUSD = 0.0
    /// One entry per UTC day of the spend period, as on Claude's daily spend chart.
    var dailyUSD: [Double] = []
    /// Models by spend in the period.
    var periodModels: [ModelShare] = []
    /// The request these dollar totals were worked out for, so a total from before a new
    /// reading or match is never added to it.
    var spendAnchorAt: Date?
    var spendPeriodStart: Date?
}

/// The token budget used to estimate session usage when real limits aren't available.
enum SessionLimit: String, CaseIterable, Identifiable {
    case peak, k500, m1, m2, m5, m10
    var id: String { rawValue }

    var tokens: Int? {
        switch self {
        case .peak: return nil
        case .k500: return 500_000
        case .m1: return 1_000_000
        case .m2: return 2_000_000
        case .m5: return 5_000_000
        case .m10: return 10_000_000
        }
    }

    var label: String { self == .peak ? "Your busiest session" : formatTokens(tokens ?? 0) + " tokens" }
}

/// "claude-opus-5-5" -> "Opus 5.5", "claude-sonnet-4-5-20250929" -> "Sonnet 4.5".
func prettyModelName(_ id: String) -> String {
    var parts = id.replacingOccurrences(of: "claude-", with: "").split(separator: "-").map(String.init)
    parts.removeAll { $0.count >= 6 && $0.allSatisfy(\.isNumber) }
    guard let family = parts.first(where: { !$0.allSatisfy(\.isNumber) }) else { return id }
    let version = parts.filter { $0.allSatisfy(\.isNumber) }.joined(separator: ".")
    return family.capitalized + (version.isEmpty ? "" : " " + version)
}
