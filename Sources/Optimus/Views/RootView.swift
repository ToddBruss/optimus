import AppKit
import SwiftUI

struct RootView: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 320)
        } detail: {
            detail
        }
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

    var body: some View {
        List(selection: $store.selection) {
            Section {
                Label("Activity", systemImage: "waveform.path.ecg")
                    .badge(store.attentionCount)
                    .tag(SidebarItem.activity)
                Label("Usage", systemImage: "chart.bar")
                    .tag(SidebarItem.usage)
            }

            Section("Projects") {
                ForEach(store.sortedProjects) { project in
                    ProjectRow(project: project)
                        .tag(SidebarItem.project(project.id))
                        .contextMenu {
                            Button("Show in Finder") { NSWorkspace.shared.open(project.url) }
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
            Text("Its tasks and schedules are removed from Optimus and any running task is stopped. The folder itself is not touched.")
        }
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

struct ProjectRow: View {
    @EnvironmentObject var store: AppStore
    let project: Project

    var body: some View {
        let tasks = store.tasks.filter { $0.projectID == project.id }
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
