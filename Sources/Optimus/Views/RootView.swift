import AppKit
import SwiftUI

struct RootView: View {
    @EnvironmentObject var store: AppStore
    @FocusState private var searching: Bool

    private var query: String { store.searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 320)
        } detail: {
            if query.isEmpty { detail } else { SearchView(query: query) }
        }
        .searchable(text: $store.searchText, placement: .sidebar, prompt: "Search tasks")
        .searchFocused($searching)
        .onReceive(store.focusSearch) { searching = true }
        // Choosing something in the sidebar ends the search.
        .onChange(of: store.selection) { store.searchText = "" }
        .alert("Optimus", isPresented: Binding(
            get: { store.alert != nil },
            set: { if !$0 { store.alert = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.alert ?? "")
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch store.selection {
        case .project(let id):
            if let project = store.project(id) {
                ProjectView(project: project).id(id)
            } else {
                ActivityView()
            }
        case .library(let kind):
            LibraryView(kind: kind).id(kind)
        case .config:
            ConfigView()
        case .schedules:
            SchedulesView()
        case .usage:
            UsageView()
        case .archive:
            ArchiveView()
        case .activity, .none:
            ActivityView()
        }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.openWindow) private var openWindow
    @State private var pendingRemoval: Project?
    /// The row a dragged task is being held over.
    @State private var dropTarget: SidebarItem?

    var body: some View {
        List(selection: $store.selection) {
            Section {
                Label("Activity", systemImage: "waveform.path.ecg")
                    .badge(store.attentionCount)
                    .tag(SidebarItem.activity)
                Label("Usage", systemImage: "chart.bar")
                    .tag(SidebarItem.usage)
                // A task dragged here from a task list is put away, under a folder for its project.
                Label("Archive", systemImage: "archivebox")
                    .badge(store.archivedCount)
                    .tag(SidebarItem.archive)
                    .dropDestination(for: TaskDrag.self) { dragged, _ in
                        dragged.map { store.archive($0.id) }.contains(true)
                    } isTargeted: { mark(.archive, $0) }
                    .modifier(DropHighlight(active: dropTarget == .archive))
                    .help("Drag a task here to archive it")
            }

            Section("Projects") {
                ForEach(store.sortedProjects) { project in
                    ProjectRow(project: project)
                        .tag(SidebarItem.project(project.id))
                        // An archived task dragged back onto its own project is listed there again.
                        .dropDestination(for: TaskDrag.self) { dragged, _ in
                            dragged.map { store.restore($0.id, to: project.id) }.contains(true)
                        } isTargeted: { mark(.project(project.id), $0) }
                        .modifier(DropHighlight(active: dropTarget == .project(project.id)))
                        .contextMenu {
                            Button("Show in Finder") { NSWorkspace.shared.open(project.url) }
                            Button("Archive Finished Tasks") { store.archiveFinished(in: project.id) }
                                .disabled(!store.tasks.contains { $0.projectID == project.id && $0.status == .completed && !$0.isArchived })
                            if !project.isGlobal {
                                Divider()
                                Button("Remove from Optimus…", role: .destructive) { pendingRemoval = project }
                            }
                        }
                }
                Button {
                    ProjectPicker.addProject(to: store)
                } label: {
                    Label("Add Project…", systemImage: "plus")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }

            Section("Program Claude") {
                ForEach(LibraryKind.allCases) { kind in
                    Label(kind.title, systemImage: kind.symbol)
                        .tag(SidebarItem.library(kind))
                }
                Label("Memory & Settings", systemImage: "doc.badge.gearshape")
                    .tag(SidebarItem.config)
                Label("Schedules", systemImage: "calendar.badge.clock")
                    .badge(store.schedules.filter(\.enabled).count)
                    .tag(SidebarItem.schedules)
            }
        }
        .listStyle(.sidebar)
        .labelStyle(SidebarLabelStyle())
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        .confirmationDialog(
            "Remove “\(pendingRemoval?.name ?? "")” from Optimus?",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })
        ) {
            Button("Remove Project", role: .destructive) {
                if let project = pendingRemoval { store.removeProject(project.id) }
                pendingRemoval = nil
            }
        } message: {
            Text("Its tasks and schedules are removed from Optimus and any running task is stopped. The folder itself is not touched. Tasks that worked in a copy of their own lose that copy, with anything not yet applied to the project.")
        }
    }

    private func mark(_ item: SidebarItem, _ over: Bool) {
        if over { dropTarget = item } else if dropTarget == item { dropTarget = nil }
    }

    private var footer: some View {
        VStack(spacing: 0) {
            if store.credits != nil {
                CreditSummary()
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .overlay(alignment: .top) { Divider() }
            }
            statusButton
        }
        .background(.bar)
    }

    private var statusButton: some View {
        Button {
            openWindow(id: "status")
        } label: {
            HStack(spacing: 8) {
                if store.runningCount > 0 {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "bolt").foregroundStyle(.secondary)
                }
                Text(summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Image(systemName: "macwindow.on.rectangle").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open the status window")
        .overlay(alignment: .top) { Divider() }
    }

    private var summary: String {
        if store.runningCount == 0 && store.queuedCount == 0 { return "Idle" }
        var parts = ["\(store.runningCount) running"]
        if store.queuedCount > 0 { parts.append("\(store.queuedCount) queued") }
        return parts.joined(separator: " · ")
    }
}

/// Marks a sidebar row while a dragged task is held over it, the way Finder marks a folder.
private struct DropHighlight: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        content.background {
            // Reaches past the row's content to where its selection highlight would be drawn.
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.accentColor.opacity(active ? 0.35 : 0))
                .padding(.horizontal, -6)
                .padding(.vertical, -5)
        }
    }
}

/// A sidebar row's icon and name. Every icon is centred in a column of one width, so the names
/// line up and a wide symbol, like the one for Subagents, never runs into its name.
struct SidebarLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration)
    }

    private struct Row: View {
        let configuration: Configuration
        /// Increased on the selected row of the window in use, where the highlight is the accent colour.
        @Environment(\.backgroundProminence) private var prominence

        var body: some View {
            HStack(spacing: 8) {
                configuration.icon
                    .imageScale(.large)
                    .foregroundStyle(prominence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
                    // The height is fixed too, so a tall symbol doesn't make its row taller than the rest.
                    .frame(width: 28, height: 16)
                configuration.title
            }
        }
    }
}

struct ProjectRow: View {
    @EnvironmentObject var store: AppStore
    let project: Project

    var body: some View {
        let tasks = store.tasks.filter { $0.projectID == project.id && !$0.isArchived }
        let running = tasks.filter { $0.status == .running }.count
        let unread = tasks.filter(\.unread).count

        HStack(spacing: 6) {
            Label(project.name, systemImage: project.isGlobal ? "globe" : "folder")
                .lineLimit(1)
            Spacer(minLength: 4)
            if running > 0 {
                ProgressView().controlSize(.mini)
                Text("\(running)").font(.caption).foregroundStyle(.secondary)
            } else if unread > 0 {
                Circle().fill(Color.accentColor).frame(width: 7, height: 7)
            }
        }
        .help(project.displayPath)
    }
}

// MARK: - Shared pieces

struct StatusGlyph: View {
    let status: TaskStatus

    var body: some View {
        Group {
            if status == .running {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: status.symbol).foregroundStyle(status.color)
            }
        }
        .frame(width: 18, height: 18)
    }
}

struct StatusPill: View {
    let status: TaskStatus

    var body: some View {
        Text(status.label)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(status.color.opacity(0.16), in: Capsule())
            .foregroundStyle(status.color)
    }
}

struct EmptyState: View {
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 34))
                .foregroundStyle(.tertiary)
            Text(title).font(.title3.weight(.semibold))
            Text(message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
