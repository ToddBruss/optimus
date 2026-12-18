import Charts
import SwiftUI

struct UsageView: View {
    @EnvironmentObject var store: AppStore

    @State private var account = AppStore.shared.usageAccount ?? AccountInfo()
    @State private var fetchedReport: String?
    @State private var models: [ModelTotals] = AppStore.shared.usageModels
    /// The newest report: this page's own, or the one the app last fetched in the background.
    private var report: String? { fetchedReport ?? store.usageReport }
    @State private var loading = false
    @State private var updatedAt: Date?

    private struct Day: Identifiable {
        let date: Date
        var cost = 0.0
        var id: Date { date }
    }

    /// Every finished or running pass with its cost, from Optimus's own records.
    private var runs: [(date: Date, cost: Double, projectID: UUID)] {
        store.tasks.flatMap { task in
            task.runs.map { (date: $0.endedAt ?? $0.startedAt, cost: $0.costUSD, projectID: task.projectID) }
        }
    }

    private func total(since date: Date?) -> Double {
        runs.filter { date == nil || $0.date >= date! }.reduce(0) { $0 + $1.cost }
    }

    private var days: [Day] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        var byDay: [Date: Day] = [:]
        for offset in 0..<14 {
            let date = calendar.date(byAdding: .day, value: -offset, to: today)!
            byDay[date] = Day(date: date)
        }
        for run in runs {
            let date = calendar.startOfDay(for: run.date)
            byDay[date]?.cost += run.cost
        }
        return byDay.values.sorted { $0.date < $1.date }
    }

    private var byProject: [(name: String, cost: Double, tasks: Int)] {
        store.projects.compactMap { project in
            let tasks = store.tasks.filter { $0.projectID == project.id }
            let cost = tasks.reduce(0) { $0 + $1.costUSD }
            return tasks.isEmpty ? nil : (project.name, cost, tasks.count)
        }
        .sorted { $0.cost > $1.cost }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let credits = store.credits { creditsSection(credits) }
                accountSection
                spendSection
                if !byProject.isEmpty || !models.isEmpty { breakdownSection }
                reportSection
            }
            .padding(20)
            .frame(maxWidth: 980, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Usage")
        .navigationSubtitle(updatedAt.map { "Updated \($0.formatted(date: .omitted, time: .shortened))" } ?? "Claude Code account and Optimus tasks")
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await refresh() }
                } label: {
                    if loading { ProgressView().controlSize(.small) } else { Label("Refresh", systemImage: "arrow.clockwise") }
                }
                .disabled(loading)
                .help("Refresh usage")
            }
        }
        .task { await refresh() }
        // Asking for /usage again while already here (menu, ⌘U, typing it) refreshes the numbers.
        .onReceive(store.usageRequested) { Task { await refresh() } }
    }

    // MARK: - Sections

    private var accountSection: some View {
        UsageCard(title: "Account") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 24) {
                    fact("Plan", account.plan.map { "\($0.capitalized) subscription" } ?? (loading ? "…" : "Unknown"))
                    if let organization = account.organization { fact("Organization", organization) }
                    if let limit = store.settings.rateLimit { fact("Usage limit", limitText(limit), color: limitColor(limit)) }
                    if let reset = store.settings.rateLimit?.resetsAt, reset > Date() {
                        fact("Resets", reset.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                if let limit = store.settings.rateLimit, limit.overageInUse == true || limit.isUsingOverage == true {
                    Label("Usage beyond the plan's included amount is turned on for this account.", systemImage: "info.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Text(balanceNote)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var balanceNote: String {
        if store.credits != nil {
            return "The credit figures above are the account's own, across every device and session. The task figures below are Claude Code's estimate for Optimus tasks only, at list prices, so the two won't match exactly."
        }
        return "Claude Code hasn't reported usage credits for this account. The dollar figures below are its estimates for Optimus tasks at list API prices."
    }

    private func creditsSection(_ credits: UsageCredits) -> some View {
        UsageCard(title: "Usage credits") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(credits.money(credits.remaining))
                        .font(.system(size: 34, weight: .semibold, design: .rounded))
                    Text("left of \(credits.money(credits.limit))")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int(credits.percent.rounded()))% used")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(CreditBar.color(for: credits))
                }
                CreditBar(credits: credits, height: 12)
                HStack(spacing: 6) {
                    Text("\(credits.money(credits.used)) spent")
                    if let reset = credits.resetsOn {
                        Text("· Resets \(reset.formatted(Date.FormatStyle(timeZone: TimeZone(identifier: "UTC")!).month(.abbreviated).day().year()))")
                    }
                    Spacer()
                    Text("Checked \(credits.fetchedAt.formatted(date: .omitted, time: .shortened))")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                if credits.limitReached {
                    Label("The spending limit has been reached.", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    private var spendSection: some View {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        return UsageCard(title: "Optimus tasks · list-price equivalent") {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    StatCard(title: "Today", value: formatCost(total(since: today)), symbol: "sun.max", color: .primary)
                    StatCard(title: "Last 7 days", value: formatCost(total(since: calendar.date(byAdding: .day, value: -6, to: today))),
                             symbol: "calendar", color: .primary)
                    StatCard(title: "Last 30 days", value: formatCost(total(since: calendar.date(byAdding: .day, value: -29, to: today))),
                             symbol: "calendar", color: .primary)
                    StatCard(title: "All time", value: formatCost(total(since: nil)), symbol: "sum", color: .primary)
                }
                Chart(days) { day in
                    BarMark(x: .value("Day", day.date, unit: .day), y: .value("Cost", day.cost))
                        .foregroundStyle(Color.accentColor.gradient)
                        .cornerRadius(3)
                }
                .chartYAxis {
                    AxisMarks { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let cost = value.as(Double.self) { Text(cost >= 10 ? String(format: "$%.0f", cost) : formatCost(cost)) }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .stride(by: .day, count: 2)) { _ in
                        AxisValueLabel(format: .dateTime.month(.abbreviated).day())
                    }
                }
                .frame(height: 150)
                Text("Tasks you have deleted are no longer counted.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var breakdownSection: some View {
        HStack(alignment: .top, spacing: 18) {
            if !byProject.isEmpty {
                UsageCard(title: "By project") {
                    Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 7) {
                        ForEach(byProject, id: \.name) { row in
                            GridRow {
                                Text(row.name).lineLimit(1)
                                Text("\(row.tasks) task\(row.tasks == 1 ? "" : "s")").foregroundStyle(.secondary)
                                Text(formatCost(row.cost)).monospacedDigit().gridColumnAlignment(.trailing)
                            }
                        }
                    }
                }
            }
            if !models.isEmpty {
                UsageCard(title: "By model") {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 7) {
                        GridRow {
                            Text("Model")
                            Text("Input").gridColumnAlignment(.trailing)
                            Text("Output").gridColumnAlignment(.trailing)
                            Text("Cached").gridColumnAlignment(.trailing)
                            Text("Cost").gridColumnAlignment(.trailing)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        ForEach(models) { model in
                            GridRow {
                                Text(model.model.replacingOccurrences(of: "claude-", with: "")).lineLimit(1)
                                Text(formatTokens(model.input + model.cacheWrite))
                                Text(formatTokens(model.output))
                                Text(formatTokens(model.cacheRead))
                                Text(formatCost(model.cost))
                            }
                            .monospacedDigit()
                        }
                    }
                    .help("Tokens used by Optimus tasks. Cached means input read back from the prompt cache, which is billed at a fraction of the normal rate.")
                }
            }
        }
        // Side-by-side cards take the height of the taller one.
        .fixedSize(horizontal: false, vertical: true)
    }

    private var reportSection: some View {
        UsageCard(title: "From Claude Code · /usage") {
            if let report {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(report.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, line in
                        reportLine(String(line))
                    }
                }
                .textSelection(.enabled)
            } else {
                Text(loading ? "Asking Claude Code…" : "Claude Code didn't return a usage report.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func reportLine(_ line: String) -> some View {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            Spacer().frame(height: 4)
        } else if trimmed.hasPrefix("Last ") || trimmed.hasPrefix("What's ") {
            Text(trimmed).font(.callout.weight(.semibold)).padding(.top, 2)
        } else if let percent = trimmed.split(separator: " ").first, percent.hasSuffix("%") {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(percent)
                    .monospacedDigit()
                    .fontWeight(.medium)
                    .frame(width: 42, alignment: .trailing)
                Text(trimmed.dropFirst(percent.count).trimmingCharacters(in: .whitespaces))
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
        } else {
            Text(trimmed).font(.callout).foregroundStyle(.secondary)
        }
    }

    // MARK: - Pieces

    private func fact(_ label: String, _ value: String, color: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.body.weight(.medium)).foregroundStyle(color)
        }
    }

    private func limitText(_ limit: RateLimitInfo) -> String {
        switch limit.status {
        case "allowed": return "Within limits"
        case "allowed_warning": return "Close to the limit"
        case "rejected": return "Limit reached"
        default: return limit.status.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    private func limitColor(_ limit: RateLimitInfo) -> Color {
        switch limit.status {
        case "allowed": return .green
        case "rejected": return .red
        default: return .orange
        }
    }

    private func refresh() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let logPaths = store.tasks.map { $0.runs.map(\.logPath) }
        let directory = store.supportDir
        let environment = AppStore.childEnvironment()
        guard let claude = store.resolveClaudePath() else {
            models = await Task.detached { UsageService.modelTotals(logsByTask: logPaths) }.value
            return
        }
        async let fetchedAccount = Task.detached {
            UsageService.account(claude: claude, directory: directory, environment: environment)
        }.value
        async let pendingReport = Task.detached {
            UsageService.report(claude: claude, directory: directory, environment: environment)
        }.value
        async let fetchedModels = Task.detached { UsageService.modelTotals(logsByTask: logPaths) }.value
        account = await fetchedAccount
        if let latest = await pendingReport { self.fetchedReport = latest; store.usageReport = latest }
        store.usageAccount = account
        // Asking for the report made Claude Code re-check the account; pick up the fresh figures.
        store.refreshCredits(fetch: false)
        models = await fetchedModels
        store.usageModels = models
        updatedAt = Date()
    }
}

/// The credit meter: how much of the account's usage credits has been spent.
struct CreditBar: View {
    let credits: UsageCredits
    var height: CGFloat = 6

    static func color(for credits: UsageCredits) -> Color {
        if credits.percent >= credits.criticalAt { return .red }
        if credits.percent >= credits.warningAt { return .orange }
        return .accentColor
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12))
                Capsule()
                    .fill(Self.color(for: credits))
                    .frame(width: max(height, geometry.size.width * credits.percent / 100))
            }
        }
        .frame(height: height)
        .accessibilityLabel("Usage credits")
        .accessibilityValue("\(Int(credits.percent.rounded())) percent used")
    }
}

/// A one-glance version for the sidebar and status window.
struct CreditSummary: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        if let credits = store.credits {
            Button {
                store.showUsage()
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("\(credits.money(credits.remaining)) left")
                            .font(.callout.weight(.medium))
                        Spacer()
                        Text("\(Int(credits.percent.rounded()))% of \(credits.money(credits.limit))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    CreditBar(credits: credits)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Usage credits · \(credits.money(credits.used)) spent · open Usage")
        }
    }
}

struct UsageCard<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased())
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }
}
