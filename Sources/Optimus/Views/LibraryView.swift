import AppKit
import SwiftUI

struct LibraryView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var drafts = DraftStore.shared
    let kind: LibraryKind

    @State private var scope: LibraryScope = .user
    @State private var items: [LibraryItem] = []
    @State private var selectedID: String?
    @State private var showingNew = false
    @State private var pendingDelete: LibraryItem?

    private var base: URL? { store.libraryBase(for: scope) }
    private var selected: LibraryItem? { items.first { $0.id == selectedID } }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                ScopePicker(scope: $scope)
                    .padding(10)
                Divider()
                List(selection: $selectedID) {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(kind == .agent ? item.name : "/\(item.name)")
                                    .font(.system(.body, design: .monospaced))
                                    .lineLimit(1)
                                if drafts.drafts[item.id] != nil {
                                    Circle().fill(Color.orange).frame(width: 6, height: 6)
                                        .help("Unsaved changes")
                                }
                            }
                            if !item.summary.isEmpty {
                                Text(item.summary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.vertical, 2)
                        .tag(item.id)
                        .contextMenu {
                            Button("Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([item.url])
                            }
                            Button("Move to Trash…", role: .destructive) { pendingDelete = item }
                        }
                    }
                }
                .listStyle(.inset)
                .overlay {
                    if items.isEmpty {
                        Text("No \(kind.title.lowercased()) here yet").foregroundStyle(.tertiary)
                    }
                }
            }
            .frame(minWidth: 220, idealWidth: 270, maxWidth: 320)

            Group {
                if let item = selected {
                    FileEditor(url: item.url, onSaved: reload).id(item.id)
                } else {
                    EmptyState(symbol: kind.symbol, title: kind.title, message: kind.blurb)
                }
            }
            .frame(minWidth: 440, maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(kind.title)
        .navigationSubtitle(kind.blurb)
        .toolbar {
            ToolbarItem {
                Button {
                    showingNew = true
                } label: {
                    Label("New \(kind.singular)", systemImage: "plus")
                }
                .help("Create a new \(kind.singular.lowercased())")
            }
        }
        .onAppear(perform: reload)
        // Claude may have written or changed files while the app was in the background.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload() }
        .onChange(of: store.runningCount) { reload() }
        .onChange(of: scope) {
            selectedID = nil
            reload()
        }
        .sheet(isPresented: $showingNew) {
            NewLibraryItemSheet(kind: kind, scope: scope) { url in
                reload()
                selectedID = url.path
            }
        }
        .confirmationDialog(
            "Move “\(pendingDelete?.name ?? "")” to the Trash?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
        ) {
            Button("Move to Trash", role: .destructive) {
                if let item = pendingDelete {
                    do {
                        try Library.trash(item)
                        drafts.drafts[item.id] = nil
                        if selectedID == item.id { selectedID = nil }
                    } catch {
                        store.alert = "Could not move it to the Trash: \(error.localizedDescription)"
                    }
                    reload()
                }
                pendingDelete = nil
            }
        } message: {
            Text(kind == .skill ? "The skill's whole folder goes to the Trash. You can put it back from there."
                                : "You can put it back from the Trash.")
        }
    }

    private func reload() {
        items = base.map { Library.list(kind, base: $0) } ?? []
    }
}

struct NewLibraryItemSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let kind: LibraryKind
    let scope: LibraryScope
    var onCreated: (URL) -> Void

    @State private var name = ""
    @State private var description = ""
    @State private var error: String?

    private var cleanName: String { Library.sanitize(name: name) }
    private var cleanDescription: String { description.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var base: URL? { store.libraryBase(for: scope) }

    /// The project a drafting task runs in: the scoped project, or Global for ~/.claude.
    private var draftingProject: Project? {
        switch scope {
        case .user: return store.projects.first(where: \.isGlobal)
        case .project(let id): return store.project(id)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New \(kind.singular)").font(.title3.weight(.semibold))

            VStack(alignment: .leading, spacing: 4) {
                TextField("Name", text: $name, prompt: Text("review-pr"))
                    .textFieldStyle(.roundedBorder)
                    .font(.input)
                if !name.isEmpty && cleanName != name {
                    Text("Will be saved as \(cleanName)").font(.caption).foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("What should it do?").font(.callout)
                TextEditor(text: $description)
                    .font(.input)
                    .frame(height: 110)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.primary.opacity(0.15)))
                Text("Start from a template and write it yourself, or let Claude draft it as a background task.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
            }

            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Draft with Claude", action: draft)
                    .disabled(cleanName.isEmpty || cleanDescription.isEmpty || draftingProject == nil)
                Button("Use Template", action: createFromTemplate)
                    .keyboardShortcut(.defaultAction)
                    .disabled(cleanName.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func createFromTemplate() {
        guard let base else { return }
        do {
            let url = try Library.create(kind, name: cleanName, description: cleanDescription, base: base)
            onCreated(url)
            dismiss()
        } catch CocoaError.fileWriteFileExists {
            error = "A \(kind.singular.lowercased()) named \(cleanName) already exists here."
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func draft() {
        guard let base, let project = draftingProject else { return }
        if FileManager.default.fileExists(atPath: Library.targetURL(kind, name: cleanName, base: base).path) {
            error = "A \(kind.singular.lowercased()) named \(cleanName) already exists here."
            return
        }
        let prompt = Library.draftingPrompt(kind, name: cleanName, description: cleanDescription, base: base)
        let id = store.createTask(projectID: project.id, prompt: prompt, continuous: false,
                                  permissionMode: .acceptEdits, model: project.defaultModel,
                                  title: "Draft \(kind.singular.lowercased()): \(cleanName)")
        dismiss()
        store.reveal(id)
    }
}

// MARK: - Memory & settings files

struct ConfigView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var drafts = DraftStore.shared
    @State private var scope: LibraryScope = .user
    @State private var selectedID: String?

    private var files: [ConfigFile] {
        var path: String?
        if case .project(let id) = scope { path = store.project(id)?.path }
        return Library.configFiles(scope: scope, projectPath: path)
    }

    var body: some View {
        let files = files
        HSplitView {
            VStack(spacing: 0) {
                ScopePicker(scope: $scope)
                    .padding(10)
                Divider()
                List(selection: $selectedID) {
                    ForEach(files) { file in
                        HStack(spacing: 8) {
                            Image(systemName: file.isJSON ? "curlybraces" : "doc.text")
                                .foregroundStyle(.secondary)
                                .frame(width: 18)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 5) {
                                    Text(file.title).font(.system(.body, design: .monospaced))
                                    if drafts.drafts[file.id] != nil && file.exists {
                                        Circle().fill(Color.orange).frame(width: 6, height: 6)
                                    }
                                }
                                Text(file.exists ? file.detail : "\(file.detail) · not created")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                        .tag(file.id)
                    }
                }
                .listStyle(.inset)
            }
            .frame(minWidth: 220, idealWidth: 270, maxWidth: 320)

            Group {
                if let file = files.first(where: { $0.id == selectedID }) {
                    FileEditor(url: file.url, starter: file.starter).id(file.id)
                } else {
                    EmptyState(symbol: "doc.badge.gearshape", title: "Memory & Settings",
                               message: "CLAUDE.md holds standing instructions. The settings files hold hooks, permissions and MCP servers. Pick a file to edit it.")
                }
            }
            .frame(minWidth: 440, maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Memory & Settings")
        .navigationSubtitle("Standing instructions, hooks, permissions and MCP servers")
        .onChange(of: scope) { selectedID = nil }
    }
}
