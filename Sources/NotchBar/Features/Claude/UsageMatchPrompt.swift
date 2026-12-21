import AppKit

/// Asks for the session numbers Claude's usage page shows, so the estimate can follow them.
///
/// Claude's own apps read your limits from Anthropic with your sign-in, which NotchBar doesn't
/// touch. Typing the two numbers in once gives the estimate a real scale and window.
@MainActor
enum UsageMatchPrompt {
    private static let help = "In Claude Code, open Account & Usage (in the Claude app, Settings › Usage) "
        + "and enter what Session (5hr) shows. Using claude in Terminal updates this on its own."

    static func run(usage: ClaudeUsageStore, vm: NotchViewModel) {
        if usage.showsSpend || usage.plan == .spend { runSpend(usage: usage, vm: vm); return }
        vm.close()
        let percent = NSTextField(string: "")
        percent.placeholderString = "e.g. 29"
        percent.alignment = .right
        percent.widthAnchor.constraint(equalToConstant: 64).isActive = true
        let picker = NSDatePicker()
        picker.datePickerElements = .hourMinute
        picker.datePickerStyle = .textFieldAndStepper
        picker.dateValue = usage.sessionResetsAt ?? Date().addingTimeInterval(5 * 3600)
        let row = NSStackView(views: [NSTextField(labelWithString: "Session"), percent, NSTextField(labelWithString: "%"),
                                      NSTextField(labelWithString: "   Resets at"), picker])
        row.spacing = 6
        row.frame = NSRect(x: 0, y: 0, width: 330, height: 26)

        var problem: String?
        // The notch is closed while this is up, so problems are shown here, not as a toast.
        while true {
            let alert = NSAlert()
            alert.messageText = "Match Claude's usage"
            alert.informativeText = problem.map { "⚠️ \($0)\n\n\(help)" } ?? help
            alert.accessoryView = row
            alert.addButton(withTitle: "Match")
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "My Plan Has a Dollar Limit…")
            alert.window.initialFirstResponder = percent
            NSApp.activate(ignoringOtherApps: true)
            let response = alert.runModal()
            if response == .alertThirdButtonReturn { runSpend(usage: usage, vm: vm); return }
            guard response == .alertFirstButtonReturn else { return }

            let text = percent.stringValue.trimmingCharacters(in: CharacterSet(charactersIn: " %"))
            guard let value = Double(text.replacingOccurrences(of: ",", with: ".")), (0...100).contains(value) else {
                problem = text.isEmpty ? "Type the Session percentage Claude shows, such as 29."
                                       : "“\(text)” isn't a percentage from 0 to 100."
                continue
            }
            guard let reset = nextOccurrence(of: picker.dateValue) else {
                problem = "Set Resets at to the time Claude shows. It should be within the next five hours."
                continue
            }
            usage.match(percent: value, resetsAt: reset) { matched in
                vm.open(.claude)
                vm.showToast(matched ? "Matched to Claude's numbers."
                    : "Couldn't match: none of this window's use came from Claude Code on this Mac yet.")
            }
            return
        }
    }

    // MARK: Spend limits

    private static let spendHelp = "In Claude, open Settings › Usage and enter what it shows, such as "
        + "“You've used $120 of your $4,000 monthly limit.” NotchBar adds what Claude Code on this Mac spends after that, "
        + "at list price, so match again now and then to stay close."

    /// Asks for the dollars used and the limit, for plans with a monthly spend limit.
    static func runSpend(usage: ClaudeUsageStore, vm: NotchViewModel) {
        vm.close()
        let status = usage.spendStatus
        func field(_ value: Double?, placeholder: String) -> NSTextField {
            let f = NSTextField(string: value.map { $0 == $0.rounded() ? String(Int($0)) : String(format: "%.2f", $0) } ?? "")
            f.placeholderString = placeholder
            f.alignment = .right
            f.widthAnchor.constraint(equalToConstant: 80).isActive = true
            return f
        }
        let used = field(nil, placeholder: "e.g. 120")
        let limit = field(status?.limit, placeholder: "e.g. 4000")
        let picker = NSDatePicker()
        picker.datePickerElements = .yearMonthDay
        picker.datePickerStyle = .textFieldAndStepper
        picker.dateValue = status?.resetsAt ?? SpendPeriod.monthly.defaultReset(after: Date())
        let amounts = NSStackView(views: [NSTextField(labelWithString: "Used  $"), used, NSTextField(labelWithString: "  of  $"), limit])
        amounts.spacing = 4
        let reset = NSStackView(views: [NSTextField(labelWithString: "Resets on"), picker])
        reset.spacing = 6
        let stack = NSStackView(views: [amounts, reset])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.frame = NSRect(x: 0, y: 0, width: 330, height: 62)

        var problem: String?
        while true {
            let alert = NSAlert()
            alert.messageText = "Match Claude's spend"
            alert.informativeText = problem.map { "⚠️ \($0)\n\n\(spendHelp)" } ?? spendHelp
            alert.accessoryView = stack
            alert.addButton(withTitle: "Match")
            alert.addButton(withTitle: "Cancel")
            if usage.spendMatch != nil { alert.addButton(withTitle: "Forget Match") }
            alert.window.initialFirstResponder = used
            NSApp.activate(ignoringOtherApps: true)
            let response = alert.runModal()
            if response == .alertThirdButtonReturn {
                usage.forgetSpendMatch()
                vm.open(.claude)
                vm.showToast("Forgot the matched spend. Showing this Mac's estimate.")
                return
            }
            guard response == .alertFirstButtonReturn else { return }

            guard let spent = dollars(used.stringValue), spent >= 0 else {
                problem = used.stringValue.isEmpty ? "Type the dollars Claude says you've used, such as 120."
                                                   : "“\(used.stringValue)” isn't an amount in dollars."
                continue
            }
            guard let cap = dollars(limit.stringValue), cap > 0 else {
                problem = "Type your monthly limit in dollars, such as 4000."
                continue
            }
            guard let resetsAt = utcMidnight(onLocalDayOf: picker.dateValue), resetsAt > Date(),
                  resetsAt.timeIntervalSinceNow < 32 * 86_400 else {
                problem = "Set Resets on to the day Claude shows, within the next month."
                continue
            }
            usage.matchSpend(used: spent, limit: cap, resetsAt: resetsAt)
            vm.open(.claude)
            vm.showToast("Matched: \(formatUSD(spent)) of \(formatUSD(cap)).")
            return
        }
    }

    /// Claude resets at midnight UTC and shows that time in your own time zone, so the day it
    /// names is the local day that midnight falls on. West of UTC that is the day before.
    private static func utcMidnight(onLocalDayOf picked: Date) -> Date? {
        let dayStart = Calendar.current.startOfDay(for: picked)
        let midnight = SpendPeriod.utc.startOfDay(for: dayStart)
        return midnight >= dayStart ? midnight : SpendPeriod.utc.date(byAdding: .day, value: 1, to: midnight)
    }

    /// "$1,240.50", "1240", "4k" -> dollars.
    private static func dollars(_ text: String) -> Double? {
        var t = text.trimmingCharacters(in: .whitespaces).lowercased()
            .replacingOccurrences(of: "$", with: "").replacingOccurrences(of: ",", with: "")
        var scale = 1.0
        if t.hasSuffix("k") { scale = 1000; t.removeLast() }
        return Double(t.trimmingCharacters(in: .whitespaces)).map { $0 * scale }
    }

    /// The picker only shows a time of day. The reset is the next time it comes round.
    private static func nextOccurrence(of picked: Date, now: Date = Date()) -> Date? {
        let calendar = Calendar.current
        let parts = calendar.dateComponents([.hour, .minute], from: picked)
        guard let reset = calendar.nextDate(after: now, matching: parts, matchingPolicy: .nextTime),
              reset.timeIntervalSince(now) <= 5 * 3600 + 60 else { return nil }
        return reset
    }
}
