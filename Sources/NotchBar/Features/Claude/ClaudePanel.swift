import SwiftUI

struct ClaudePanel: View {
    @ObservedObject var vm: NotchViewModel
    @ObservedObject var usage: ClaudeUsageStore
    @State private var shownFraction = 0.0

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let now = ctx.date
            HStack(alignment: .center, spacing: 20) {
                if usage.showsSpend, let spend = usage.spendStatus {
                    spendRing(spend)
                    spendDetails(spend, now: now)
                        .frame(width: 236, alignment: .leading)
                    spendActivity(spend, now: now)
                } else {
                    ring
                    details(now: now)
                        .frame(width: 236, alignment: .leading)
                    activity
                }
            }
            .frame(height: 112)
        }
        .onAppear {
            withAnimation(.spring(response: 0.9, dampingFraction: 0.8).delay(0.1)) { shownFraction = usage.ringFraction }
        }
        .onChange(of: usage.ringFraction) { _, f in
            withAnimation(.spring(response: 0.7, dampingFraction: 0.85)) { shownFraction = f }
        }
    }

    private var ring: some View {
        ringShape(color: usageColor(usage.sessionFraction)) {
            VStack(spacing: 1) {
                Text("\(Int((usage.sessionFraction * 100).rounded()))%")
                    .font(.system(size: 24, weight: .semibold, design: .rounded))
                    .contentTransition(.numericText(value: usage.sessionFraction))
                Text(usage.sessionIsReal ? "session" : "est. session")
                    .font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(0.5))
            }
        }
    }

    private func ringShape(color: Color, @ViewBuilder label: () -> some View) -> some View {
        ZStack {
            Circle().stroke(.white.opacity(0.09), lineWidth: 10)
            Circle()
                .trim(from: 0, to: max(0.002, shownFraction))
                .stroke(AngularGradient(colors: [color.opacity(0.75), color], center: .center,
                                        startAngle: .degrees(0), endAngle: .degrees(360 * max(0.01, shownFraction))),
                        style: StrokeStyle(lineWidth: 10, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .shadow(color: color.opacity(0.45), radius: 6)
            label()
        }
        .frame(width: 104, height: 104)
    }

    // MARK: Spend limit

    private func spendRing(_ spend: SpendStatus) -> some View {
        ringShape(color: usageColor(spend.fraction)) {
            VStack(spacing: 1) {
                Text(formatUSD(spend.spent, compact: true))
                    .font(.system(size: spend.spent >= 1000 ? 19 : 21, weight: .semibold, design: .rounded))
                    .minimumScaleFactor(0.7).lineLimit(1)
                    .contentTransition(.numericText(value: spend.spent))
                Text(spend.limit.map { "of \(formatUSD($0, compact: true))" } ?? "est. spend")
                    .font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(0.5))
            }
            .padding(.horizontal, 14)
        }
    }

    private func spendDetails(_ spend: SpendStatus, now: Date) -> some View {
        let reset = spend.resetsAt.formatted(.dateTime.month(.abbreviated).day())
        let countdown = formatCountdown(to: spend.resetsAt, now: now).map { " · in \($0)" } ?? ""
        return VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(spend.label).font(.system(size: 13.5, weight: .semibold))
                    if usage.activity != .idle { ActivityBadge(activity: usage.activity) }
                }
                Text("Resets \(reset)\(countdown)")
                    .font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.55))
            }
            if let limit = spend.limit {
                PaceBar(fraction: spend.fraction, elapsed: spend.elapsed(at: now),
                        trailing: paceText(spent: spend.spent, limit: limit, resetsAt: spend.resetsAt, now: now))
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Limit not set").font(.system(size: 11, weight: .semibold))
                    Text("Match Claude to add your limit").font(.system(size: 10)).foregroundStyle(.white.opacity(0.45))
                }
            }
            HStack(spacing: 16) {
                stat("Today", formatUSD(usage.snapshot.todayUSD, compact: true))
                stat("7 days", formatUSD(usage.snapshot.weekUSD, compact: true))
                stat("This Mac", formatUSD(usage.snapshot.periodUSD, compact: true))
            }
            .help("Claude Code on this Mac at list price. Chat and other computers aren't included.")
        }
    }

    /// "$3,758 left · ~$342/day".
    private func paceText(spent: Double, limit: Double, resetsAt: Date, now: Date) -> String {
        let left = limit - spent
        guard left > 0 else { return "Limit reached" }
        let days = max(1, resetsAt.timeIntervalSince(now) / 86_400)
        return "\(formatUSD(left, compact: true)) left · ~\(formatUSD(left / days, compact: true))/day"
    }

    private func spendActivity(_ spend: SpendStatus, now: Date) -> some View {
        let days = usage.snapshot.dailyUSD
        let peak = max(0.01, days.max() ?? 0)
        let today = Int(now.timeIntervalSince(spend.periodStart) / 86_400)
        return VStack(alignment: .leading, spacing: 7) {
            SectionLabel(text: "Daily spend")
            HStack(alignment: .bottom, spacing: days.count > 20 ? 1.5 : 2.5) {
                ForEach(Array(days.enumerated()), id: \.offset) { i, v in
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(i > today ? .white.opacity(0.05)
                              : v > 0 ? Color.claude.opacity(0.35 + 0.65 * v / peak) : .white.opacity(0.1))
                        .frame(width: days.count > 20 ? 3 : 4, height: max(3, 34 * CGFloat(v / peak)))
                }
            }
            .frame(height: 34, alignment: .bottom)
            .help("Claude Code on this Mac, per UTC day, at list price")
            VStack(alignment: .leading, spacing: 3) {
                ForEach(usage.snapshot.periodModels.prefix(2)) { m in
                    HStack(spacing: 5) {
                        Circle().fill(m.id == usage.snapshot.periodModels.first?.id ? Color.claude : .white.opacity(0.4)).frame(width: 5, height: 5)
                        Text(m.name).font(.system(size: 10.5, weight: .medium)).lineLimit(1)
                        Spacer(minLength: 2)
                        Text(formatUSD(m.usd, compact: true)).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.white.opacity(0.45))
                    }
                }
            }
            Spacer(minLength: 0)
            spendSourceLine(spend)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func spendSourceLine(_ spend: SpendStatus) -> some View {
        if case .claudeCode(let at) = spend.source {
            Label("From Claude Code · \(at.formatted(.relative(presentation: .named)))", systemImage: "checkmark.circle.fill")
                .font(.system(size: 9.5, weight: .medium)).foregroundStyle(.white.opacity(0.4))
                .labelStyle(.titleAndIcon).lineLimit(1)
        } else {
            Button { UsageMatchPrompt.runSpend(usage: usage, vm: vm) } label: {
                HStack(spacing: 4) {
                    if case .matched(let at) = spend.source {
                        Text("Matched \(at.formatted(.relative(presentation: .named))) ·").foregroundStyle(.white.opacity(0.4))
                        Text("Rematch").foregroundStyle(Color.claude)
                    } else {
                        Text("List-price estimate ·").foregroundStyle(.white.opacity(0.4))
                        Text("Match Claude").foregroundStyle(Color.claude)
                    }
                }
                .font(.system(size: 9.5, weight: .medium)).lineLimit(1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Type in the spend Claude's usage page shows")
        }
    }

    private func details(now: Date) -> some View {
        let snap = usage.snapshot
        let reset = formatCountdown(to: usage.sessionResetsAt, now: now)
        return VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Current session").font(.system(size: 13.5, weight: .semibold))
                    if usage.activity != .idle { ActivityBadge(activity: usage.activity) }
                }
                Text(reset.map { "Resets in \($0)" } ?? "No active session")
                    .font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.55))
            }
            weekly(now: now)
            if usage.weeklyWindows.count < 2 {
            HStack(spacing: 16) {
                stat("Session", formatTokens(snap.sessionTokens))
                stat("Today", formatTokens(snap.todayTokens))
                stat("Replies", "\(snap.sessionMessages)")
            }
            }
        }
    }

    @ViewBuilder private func weekly(now: Date) -> some View {
        let windows = usage.weeklyWindows
        if windows.isEmpty, usage.spendStatus != nil {
            spendBar(now: now)
        } else if windows.isEmpty {
            // Without Claude Code's numbers there is no honest weekly percentage, so show the volume.
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text("This week").font(.system(size: 11, weight: .semibold))
                    Text(formatTokens(usage.snapshot.weekTokens) + " tokens")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit()).foregroundStyle(Color.claude)
                }
                Text(weeklyHint)
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
            }
        } else {
            VStack(alignment: .leading, spacing: 7) {
                ForEach(windows.prefix(usage.spendStatus == nil ? 2 : 1)) { w in
                    LimitBar(title: w.label, fraction: w.percent / 100,
                             trailing: formatCountdown(to: w.resetsAt, now: now).map { "resets in \($0)" } ?? "")
                }
                spendBar(now: now)
            }
        }
    }

    /// A spend limit Claude reports beside a live session.
    @ViewBuilder private func spendBar(now: Date) -> some View {
        if let spend = usage.spendStatus {
            LimitBar(title: spend.label, fraction: spend.fraction,
                     trailing: "\(formatUSD(spend.spent, compact: true))" + (spend.limit.map { " of \(formatUSD($0, compact: true))" } ?? ""))
        }
    }

    private var weeklyHint: String {
        if usage.sessionIsReal { return "Weekly limit isn't shared with Claude Code" }
        if usage.isConnected { return "Weekly % comes from claude in Terminal" }
        return "Connect to see your real limits"
    }

    private var activity: some View {
        let snap = usage.snapshot
        let peak = max(1, snap.buckets.max() ?? 1)
        return VStack(alignment: .leading, spacing: 7) {
            SectionLabel(text: "Activity")
            HStack(alignment: .bottom, spacing: 2.5) {
                ForEach(Array(snap.buckets.enumerated()), id: \.offset) { _, v in
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(v > 0 ? Color.claude.opacity(0.35 + 0.65 * Double(v) / Double(peak)) : .white.opacity(0.08))
                        .frame(width: 4, height: max(3, 34 * CGFloat(v) / CGFloat(peak)))
                }
            }
            .frame(height: 34, alignment: .bottom)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(snap.models.prefix(2)) { m in
                    HStack(spacing: 5) {
                        Circle().fill(m.id == snap.models.first?.id ? Color.claude : .white.opacity(0.4)).frame(width: 5, height: 5)
                        Text(m.name).font(.system(size: 10.5, weight: .medium)).lineLimit(1)
                        Spacer(minLength: 2)
                        Text(formatTokens(m.tokens)).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.white.opacity(0.45))
                    }
                }
            }
            Spacer(minLength: 0)
            sourceLine
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var sourceLine: some View {
        if !usage.hasHooks {
            Button(action: connect) {
                HStack(spacing: 5) {
                    Image(systemName: "link").font(.system(size: 9.5, weight: .bold))
                    Text(usage.isConnected ? "Turn on instant activity" : "Connect Claude Code")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 10).frame(height: 22)
                .background(Capsule().fill(Color.claude))
            }
            .buttonStyle(PressableStyle(scale: 0.95))
        } else if usage.usesRealLimits, let updated = usage.limits?.updatedAt {
            Label("Live from Claude Code · \(updated.formatted(.relative(presentation: .named)))", systemImage: "checkmark.circle.fill")
                .font(.system(size: 9.5, weight: .medium)).foregroundStyle(.white.opacity(0.4))
                .labelStyle(.titleAndIcon)
        } else {
            // Only the terminal app reports plan limits. Anyone else can type in what Claude shows.
            Button { UsageMatchPrompt.run(usage: usage, vm: vm) } label: {
                HStack(spacing: 4) {
                    Text(estimateNote).foregroundStyle(.white.opacity(0.4))
                    Text(usage.calibration?.manual == true ? "Rematch" : "Match Claude").foregroundStyle(Color.claude)
                }
                .font(.system(size: 9.5, weight: .medium)).lineLimit(1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Type in the session numbers from Claude's usage page")
        }
    }

    private var estimateNote: String {
        guard let calibration = usage.calibration else { return "Estimated ·" }
        let when = calibration.at.formatted(.relative(presentation: .named))
        return calibration.manual ? "Estimated, matched \(when) ·" : "Estimated from Terminal \(when) ·"
    }

    private func connect() {
        switch usage.connect() {
        case .connected:
            vm.showToast("Connected. Claude's activity now shows the moment it starts and stops.")
        case .connectedKeepingStatusLine:
            vm.showToast("Connected. Your own status line was kept, so limits stay estimated.")
        case .failed(let reason):
            vm.showToast("Couldn't connect: \(reason)")
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value).font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
            Text(title).font(.system(size: 9.5, weight: .medium)).foregroundStyle(.white.opacity(0.45))
        }
    }
}

struct LimitBar: View {
    let title: String
    let fraction: Double
    let trailing: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(title).font(.system(size: 11, weight: .semibold))
                Text("\(Int((fraction * 100).rounded()))%").font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(usageColor(fraction))
                Spacer(minLength: 4)
                Text(trailing).font(.system(size: 10)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.09))
                    Capsule().fill(usageColor(fraction).gradient)
                        .frame(width: max(5, g.size.width * min(1, fraction)))
                }
            }
            .frame(height: 5)
        }
    }
}

/// Spend so far, with a tick where spend would be if it were spread evenly over the period.
struct PaceBar: View {
    let fraction: Double
    let elapsed: Double
    let trailing: String

    var body: some View {
        let ahead = fraction > elapsed + 0.02
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("Used").font(.system(size: 11, weight: .semibold))
                Text("\(Int((fraction * 100).rounded()))%").font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(usageColor(fraction))
                Spacer(minLength: 4)
                Text(trailing).font(.system(size: 10)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.09))
                    Capsule().fill(usageColor(fraction).gradient)
                        .frame(width: max(5, g.size.width * min(1, fraction)))
                    // Where an even pace would be by now.
                    RoundedRectangle(cornerRadius: 1)
                        .fill(.white.opacity(ahead ? 0.9 : 0.55))
                        .frame(width: 2, height: 9)
                        .offset(x: min(g.size.width - 2, max(0, g.size.width * elapsed - 1)))
                }
            }
            .frame(height: 5)
            .help(ahead ? "Ahead of an even pace for the period" : "Within an even pace for the period")
        }
    }
}

/// "Working" while Claude Code writes, "Needs you" while it waits for an approval.
struct ActivityBadge: View {
    let activity: ClaudeActivity
    @State private var pulse = false

    var body: some View {
        let color = activity == .waiting ? Color.claudeWaiting : .claude
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 5, height: 5)
                .scaleEffect(pulse ? 1.35 : 0.8).opacity(pulse ? 1 : 0.5)
            Text(activity == .waiting ? "Needs you" : "Working").font(.system(size: 10, weight: .semibold)).foregroundStyle(color)
        }
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(Capsule().fill(color.opacity(0.14)))
        .onAppear { withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { pulse = true } }
    }
}
