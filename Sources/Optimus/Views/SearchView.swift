import SwiftUI

/// The tasks that match what is typed in the sidebar's search field, with the chosen one
/// alongside. Shown in place of whatever the sidebar has selected while a search is under way.
struct SearchView: View {
    @EnvironmentObject var store: AppStore
    let query: String
    @State private var hits: [SearchHit]?

    private var selectedTask: AgentTask? {
        guard let id = store.selectedTaskID, hits?.contains(where: { $0.id == id }) == true else { return nil }
        return store.task(id)
    }

    var body: some View {
        HSplitView {
            results
                .frame(minWidth: 240, idealWidth: 300, maxWidth: 380)
            Group {
                if let task = selectedTask {
                    TaskDetailView(task: task).id(task.id)
                } else {
                    EmptyState(symbol: "magnifyingglass", title: "Search",
                               message: "Looks in every task's title, in what you asked, and in what Claude said and did, across all projects and the Archive.")
                }
            }
            .frame(minWidth: 440, maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Search")
        .navigationSubtitle(subtitle)
        .task(id: query) {
            // Wait for a pause in the typing before reading through the logs.
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let found = await store.search(query)
            if !Task.isCancelled { hits = found }
        }
    }

    private var subtitle: String {
        guard let hits else { return "Searching…" }
        return hits.isEmpty ? "No tasks mention “\(query)”" : "\(hits.count) task\(hits.count == 1 ? "" : "s") mention “\(query)”"
    }

    @ViewBuilder
    private var results: some View {
        if let hits {
            List(selection: $store.selectedTaskID) {
                ForEach(hits) { hit in
                    if let task = store.task(hit.id) {
                        SearchHitRow(task: task, hit: hit, query: query,
                                     projectName: store.project(task.projectID)?.name ?? "—")
                            .tag(hit.id)
                    }
                }
            }
            .listStyle(.inset)
            .overlay {
                if hits.isEmpty {
                    Text(query.trimmingCharacters(in: .whitespaces).count < 2 ? "Type at least two letters" : "Nothing found")
                        .foregroundStyle(.tertiary)
                }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct SearchHitRow: View {
    let task: AgentTask
    let hit: SearchHit
    let query: String
    let projectName: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            StatusGlyph(status: task.status)
            VStack(alignment: .leading, spacing: 2) {
                Text(task.title).lineLimit(1)
                if hit.place != "Title" {
                    Text(marked(hit.snippet))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                HStack(spacing: 4) {
                    Text(projectName)
                    if task.isArchived { Text("· archived") }
                    Text("· \(hit.place)")
                    Text("· \((task.finishedAt ?? task.updatedAt).formatted(.relative(presentation: .named)))")
                }
                .font(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            }
        }
        .padding(.vertical, 3)
    }

    /// The snippet with the words searched for picked out.
    private func marked(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let found = result.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) {
            result[found].foregroundColor = .primary
            result[found].font = .callout.weight(.semibold)
        }
        return result
    }
}

/// Asks for a task's new name. Attach it to a view and set the task to be renamed.
struct RenameTask: ViewModifier {
    @EnvironmentObject var store: AppStore
    @Binding var task: AgentTask?
    @State private var name = ""

    func body(content: Content) -> some View {
        content
            .alert("Rename Task", isPresented: Binding(get: { task != nil }, set: { if !$0 { task = nil } })) {
                TextField("Name", text: $name)
                Button("Rename") {
                    if let task { store.rename(task.id, to: name) }
                    task = nil
                }
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Cancel", role: .cancel) { task = nil }
            }
            .onChange(of: task?.id) { name = task?.title ?? "" }
    }
}

extension View {
    func renames(_ task: Binding<AgentTask?>) -> some View { modifier(RenameTask(task: task)) }
}
