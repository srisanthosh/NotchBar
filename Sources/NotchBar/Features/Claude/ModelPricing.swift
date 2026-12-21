import Foundation

/// Anthropic's published API list prices, used to turn transcript tokens into dollars for spend
/// limits. These are estimates, not your bill: Claude counts spend on its side, and an
/// organization can have its own rates.
enum ModelPricing {
    /// Dollars per million tokens.
    struct Rate: Equatable {
        var input: Double
        var output: Double
        var cacheRead: Double
    }

    /// Most specific first: "opus-5-5" must match before "opus-5".
    private static let table: [(String, Rate)] = [
        ("fable-5-2", Rate(input: 8, output: 40, cacheRead: 0.20)),
        ("mythos-5-2", Rate(input: 8, output: 40, cacheRead: 0.20)),
        ("fable-5-1", Rate(input: 10, output: 50, cacheRead: 0.25)),
        ("mythos-5-1", Rate(input: 10, output: 50, cacheRead: 0.25)),
        ("fable-5", Rate(input: 10, output: 50, cacheRead: 1)),
        ("mythos-5", Rate(input: 10, output: 50, cacheRead: 1)),
        ("opus-5-5", Rate(input: 4, output: 20, cacheRead: 0.20)),
        ("opus-5", Rate(input: 5, output: 25, cacheRead: 0.50)),
        ("opus-4", Rate(input: 5, output: 25, cacheRead: 0.50)),
        ("sonnet-5-5", Rate(input: 2, output: 10, cacheRead: 0.10)),
        ("sonnet-5", Rate(input: 2, output: 10, cacheRead: 0.20)),
        ("sonnet-4", Rate(input: 3, output: 15, cacheRead: 0.30)),
        ("haiku-5-5", Rate(input: 0.10, output: 0.50, cacheRead: 0.01)),
        ("haiku-4", Rate(input: 1, output: 5, cacheRead: 0.10)),
    ]

    /// Unknown models are priced by family, at the newest model's rates.
    static func rate(for model: String) -> Rate {
        if let hit = table.first(where: { model.contains($0.0) }) { return hit.1 }
        if model.contains("fable") || model.contains("mythos") { return table[0].1 }
        if model.contains("sonnet") { return table[9].1 }
        if model.contains("haiku") { return table[12].1 }
        return table[6].1
    }

    /// What one reply cost, from the `usage` object Claude Code writes to its transcript.
    static func usd(model: String, usage: [String: Any]) -> Double {
        func count(_ key: String, in object: [String: Any] = usage) -> Double { (object[key] as? NSNumber)?.doubleValue ?? 0 }
        let input = count("input_tokens"), output = count("output_tokens")
        let cacheRead = count("cache_read_input_tokens"), cacheWrite = count("cache_creation_input_tokens")
        // Writes to the one-hour cache cost 2x input, five-minute writes 1.25x.
        let hourWrite = min(cacheWrite, (usage["cache_creation"] as? [String: Any]).map { count("ephemeral_1h_input_tokens", in: $0) } ?? 0)

        var rate = rate(for: model)
        // Haiku 5.5 prompts over 100K tokens are billed at $0.50 / $2.50.
        if model.contains("haiku-5-5"), input + cacheRead + cacheWrite > 100_000 {
            rate = Rate(input: 0.50, output: 2.50, cacheRead: 0.05)
        }
        var cost = input * rate.input + output * rate.output + cacheRead * rate.cacheRead
            + (cacheWrite - hourWrite) * rate.input * 1.25 + hourWrite * rate.input * 2
        // Fast mode doubles every price.
        if usage["speed"] as? String == "fast" { cost *= 2 }
        return cost / 1_000_000
    }
}

/// "$0.00", "$12.40", "$123", "$1,240", "$12.4K". `short` turns thousands into "$4K" or "$1.2K".
func formatUSD(_ value: Double, compact: Bool = false, short: Bool = false) -> String {
    let v = max(0, value)
    if (compact && v >= 10_000) || (short && v >= 1000) { return String(format: "$%.1fK", v / 1000).replacingOccurrences(of: ".0K", with: "K") }
    if v >= 100 {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.maximumFractionDigits = 0
        f.locale = Locale(identifier: "en_US")
        return "$" + (f.string(from: NSNumber(value: v.rounded())) ?? "\(Int(v))")
    }
    return String(format: "$%.2f", v)
}
