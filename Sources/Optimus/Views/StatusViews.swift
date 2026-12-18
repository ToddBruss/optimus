import AppKit
import SwiftUI

/// The list of live and recent work, shared by the Activity page, the status window and the menu bar.
///
/// Finished cards can be dragged into a new order. That is the system's own list reordering
/// (the dragged row follows the pointer and the others slide apart), not custom gesture code.
struct StatusList: View {
    @EnvironmentObject var store: AppStore
    var recentLimit = 8
    var onOpen: (UUID) -> Void

    private var active: [AgentTask] {
        store.tasks.filter { $0.status.isActive && !$0.isArchived }
            .sorted { ($0.status == .running ? 0 : 1, $0.updatedAt) < ($1.status == .running ? 0 : 1, $1.updatedAt) }
    }

    private var recent: [AgentTask] { Array(store.recentTasks.prefix(recentLimit)) }

    var body: some View {
        if active.isEmpty && recent.isEmpty {
            EmptyState(symbol: "bolt", title: "Nothing running",
                       message: "Start a task in a project and it will show up here.")
        } else {
            List {
                if !active.isEmpty {
                    header("Now")
                    ForEach(active) { task in
                        card(StatusRow(taskID: task.id, onOpen: onOpen))
                    }
                }
                if !recent.isEmpty {
                    header("Recent")
                    ForEach(recent) { task in
                        card(StatusRow(taskID: task.id, onOpen: onOpen))
                            .background(GapReorderStyle())
                            .contextMenu {
                                Button("Move to Top") {
                                    if let first = recent.first { store.moveRecent(task.id, onto: first.id) }
                                }
                                .disabled(recent.first?.id == task.id)
                                Button("Sort by Most Recent") { store.resetRecentOrder() }
                                    .disabled(store.settings.recentOrder?.isEmpty ?? true)
                                Divider()
                                Button("Archive") { store.archive(task.id) }
                            }
                    }
                    .onMove { source, destination in
                        var ids = recent.map(\.id)
                        ids.move(fromOffsets: source, toOffset: destination)
                        store.setRecentOrder(visible: ids)
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
    }

    private func card(_ row: some View) -> some View {
        row
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 3, leading: 12, bottom: 3, trailing: 12))
    }

    private func header(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.top, 8)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 12))
    }
}

/// Asks the table behind the list to open a gap for a dragged row, instead of drawing an
/// insertion line. If the list is ever not table-backed this quietly does nothing.
private struct GapReorderStyle: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { [weak view] in
            var current = view?.superview
            while let candidate = current {
                if let table = candidate as? NSTableView {
                    if table.draggingDestinationFeedbackStyle != .gap {
                        table.draggingDestinationFeedbackStyle = .gap
                        if ProcessInfo.processInfo.environment["OPTIMUS_SNAPSHOT"] != nil {
                            FileHandle.standardError.write(Data("gap reorder style applied to table\n".utf8))
                        }
                    }
                    return
                }
                current = candidate.superview
            }
        }
    }
}

struct StatusRow: View {
    @EnvironmentObject var store: AppStore
    let taskID: UUID
    var onOpen: (UUID) -> Void

    var body: some View {
        if let task = store.task(taskID) {
            StatusRowContent(task: task, onOpen: onOpen)
        }
    }
}

struct StatusRowContent: View {
    @EnvironmentObject var store: AppStore
    let task: AgentTask
    var onOpen: (UUID) -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            StatusGlyph(status: task.status).padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(task.title).fontWeight(.medium).lineLimit(1)
                    if task.unread {
                        Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                    }
                }
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    Text(store.project(task.projectID)?.name ?? "—")
                    if task.continuous {
                        Text("· pass \(task.iteration + 1) of \(task.maxIterations)")
                    }
                    if task.costUSD > 0 { Text("· \(formatCost(task.costUSD))") }
                }
                .font(.caption)
                .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 6)

            VStack(alignment: .trailing, spacing: 4) {
                if task.status == .running, let started = task.startedAt {
                    Text(started, style: .timer)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else if let finished = task.finishedAt {
                    Text(finished, style: .relative)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                if task.status.isActive {
                    Button {
                        store.stop(task.id)
                    } label: {
                        Image(systemName: "stop.fill")
                    }
                    .buttonStyle(.borderless)
                    .help("Stop this task")
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(hovering ? Color.primary.opacity(0.08) : Color.primary.opacity(0.04))
        )
        .contentShape(RoundedRectangle(cornerRadius: 9))
        .onHover { hovering = $0 }
        .onTapGesture { onOpen(task.id) }
    }

    private var subtitle: String {
        switch task.status {
        case .running: return task.activity.isEmpty ? "Working…" : task.activity
        case .queued:
            if let retry = task.retryAt, retry > Date() {
                return task.waitingOnLimit == true
                    ? "Usage limit reached — carries on at \(formatWhen(retry))"
                    : "Last pass failed — retrying at \(formatWhen(retry))"
            }
            return task.activity.isEmpty ? "Waiting for a free slot" : task.activity
        default: return task.lastMessage.isEmpty ? task.status.label : plainSnippet(task.lastMessage)
        }
    }
}

// MARK: - Activity page

struct ActivityView: View {
    @EnvironmentObject var store: AppStore

    private var spend: Double { store.tasks.reduce(0) { $0 + $1.costUSD } }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                StatCard(title: "Running", value: "\(store.runningCount)", symbol: "bolt.fill", color: .blue)
                StatCard(title: "Queued", value: "\(store.queuedCount)", symbol: "clock", color: .secondary)
                StatCard(title: "Needs you", value: "\(store.attentionCount)", symbol: "hand.raised.fill", color: .orange)
                StatCard(title: "Spend", value: formatCost(spend), symbol: "dollarsign.circle", color: .green)
            }
            .padding([.horizontal, .top], 16)
            .padding(.bottom, 4)

            StatusList(recentLimit: 30) { store.reveal($0) }
        }
        .navigationTitle("Activity")
        .navigationSubtitle("Every project, in one place")
    }
}

struct StatCard: View {
    let title: String
    let value: String
    let symbol: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 26, weight: .semibold, design: .rounded))
                .foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Status window and menu bar

struct StatusWindowView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            StatusSummaryBar()
            if store.credits != nil {
                CreditSummary().padding(.horizontal, 14).padding(.bottom, 10)
            }
            Divider()
            StatusList { id in
                store.reveal(id)
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }
}

struct StatusSummaryBar: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        HStack(spacing: 14) {
            Label("\(store.runningCount) running", systemImage: "bolt.fill")
                .foregroundStyle(store.runningCount > 0 ? Color.blue : Color.secondary)
            Label("\(store.queuedCount) queued", systemImage: "clock")
                .foregroundStyle(.secondary)
            Spacer()
            if store.attentionCount > 0 {
                Label("\(store.attentionCount)", systemImage: "hand.raised.fill")
                    .foregroundStyle(.orange)
                    .help("Tasks that need your attention")
            }
        }
        .font(.callout.weight(.medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

struct MenuBarView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            StatusSummaryBar()
            if store.credits != nil {
                CreditSummary().padding(.horizontal, 14).padding(.bottom, 10)
            }
            Divider()
            StatusList(recentLimit: 5) { id in
                store.reveal(id)
                showMain()
            }
            .frame(height: 320)
            Divider()
            HStack {
                Button("Open Optimus") { showMain() }
                Button("Status Window") { openWindow(id: "status") }
                Button("Usage") { store.showUsage() }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .padding(10)
        }
        .frame(width: 380)
    }

    private func showMain() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}
