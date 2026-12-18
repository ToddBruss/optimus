import AppKit
import SwiftUI

/// Tasks that have been put away. Each sits in a folder for the project it belongs to; a folder
/// appears with its first archived task and goes when the last one is restored or deleted.
struct ArchiveView: View {
    @EnvironmentObject var store: AppStore

    private var selectedTask: AgentTask? {
        guard let id = store.selectedTaskID else { return nil }
        return store.tasks.first { $0.id == id && $0.isArchived }
    }

    var body: some View {
        let folders = store.archiveFolders
        Group {
            if folders.isEmpty {
                EmptyState(symbol: "archivebox", title: "Nothing archived",
                           message: "Drag a task from a project's list onto Archive in the sidebar to put it away. It is kept here, in a folder for its project.")
            } else {
                HSplitView {
                    ArchiveListColumn(folders: folders)
                        .frame(minWidth: 220, idealWidth: 270, maxWidth: 320)

                    Group {
                        if let task = selectedTask {
                            TaskDetailView(task: task).id(task.id)
                        } else {
                            EmptyState(symbol: "archivebox", title: "Archive",
                                       message: "Select a task to read it. To carry on with one, restore it, or drag it back onto its project in the sidebar.")
                        }
                    }
                    .frame(minWidth: 440, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .navigationTitle("Archive")
        .navigationSubtitle(subtitle(folders))
    }

    private func subtitle(_ folders: [(project: Project, tasks: [AgentTask])]) -> String {
        let count = folders.reduce(0) { $0 + $1.tasks.count }
        guard count > 0 else { return "Tasks you have put away" }
        return "\(count) task\(count == 1 ? "" : "s") in \(folders.count) project\(folders.count == 1 ? "" : "s")"
    }
}

struct ArchiveListColumn: View {
    @EnvironmentObject var store: AppStore
    let folders: [(project: Project, tasks: [AgentTask])]
    /// Folders the user has closed. They start open.
    @State private var closed: Set<UUID> = []
    @State private var pendingDelete: AgentTask?

    var body: some View {
        List(selection: $store.selectedTaskID) {
            ForEach(folders, id: \.project.id) { folder in
                DisclosureGroup(isExpanded: isOpen(folder.project.id)) {
                    ForEach(folder.tasks) { task in
                        TaskRow(task: task)
                            .tag(task.id)
                            // Dragged back onto its project in the sidebar, the task is restored.
                            .draggable(TaskDrag(id: task.id))
                            .contextMenu {
                                Button("Restore to \(folder.project.name)") { store.unarchive(task.id) }
                                Divider()
                                Button("Delete Task…", role: .destructive) { pendingDelete = task }
                            }
                    }
                } label: {
                    Label(folder.project.name, systemImage: folder.project.isGlobal ? "globe" : "folder")
                        .lineLimit(1)
                        .badge(folder.tasks.count)
                        .help(folder.project.displayPath)
                        .contextMenu {
                            Button("Show in Finder") { NSWorkspace.shared.open(folder.project.url) }
                            Button("Open Project") {
                                store.selection = .project(folder.project.id)
                                store.selectedTaskID = nil
                            }
                            Divider()
                            Button("Restore All") {
                                for task in folder.tasks { store.unarchive(task.id) }
                            }
                        }
                }
            }
        }
        .listStyle(.inset)
        .confirmationDialog(
            "Delete “\(pendingDelete?.title ?? "")”?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
        ) {
            Button("Delete Task", role: .destructive) {
                if let task = pendingDelete { store.deleteTask(task.id) }
                pendingDelete = nil
            }
        } message: {
            Text(pendingDelete.map(deletionWarning) ?? "")
        }
    }

    private func isOpen(_ id: UUID) -> Binding<Bool> {
        Binding(get: { !closed.contains(id) },
                set: { open in
                    if open { closed.remove(id) } else { closed.insert(id) }
                })
    }
}
