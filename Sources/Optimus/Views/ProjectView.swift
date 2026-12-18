import AppKit
import SwiftUI

struct ProjectView: View {
    @EnvironmentObject var store: AppStore
    let project: Project

    private var selectedTask: AgentTask? {
        guard let id = store.selectedTaskID else { return nil }
        return store.tasks.first { $0.id == id && $0.projectID == project.id && !$0.isArchived }
    }

    var body: some View {
        HSplitView {
            TaskListColumn(project: project)
                .frame(minWidth: 220, idealWidth: 270, maxWidth: 320)

            Group {
                if let task = selectedTask {
                    TaskDetailView(task: task).id(task.id)
                } else {
                    NewTaskView(project: project)
                }
            }
            .frame(minWidth: 440, maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(project.name)
        .navigationSubtitle(project.displayPath)
        .toolbar {
            ToolbarItemGroup {
                Button {
                    NSWorkspace.shared.open(project.url)
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
                .help("Show the project folder in Finder")

                Button {
                    store.selectedTaskID = nil
                } label: {
                    Label("New Task", systemImage: "square.and.pencil")
                }
                .help("Start a new task in this project")
            }
        }
    }
}

/// What deleting several tasks takes with them, for the confirmation.
func deletionWarning(_ tasks: [AgentTask]) -> String {
    if tasks.count == 1 { return deletionWarning(tasks[0]) }
    var text = "Their transcripts are removed from Optimus."
    if tasks.contains(where: { $0.status == .running }) { text = "Those still running will be stopped. " + text }
    text += tasks.contains(where: { $0.worktree != nil })
        ? " Tasks that worked in a copy of their own lose that copy, with anything not yet applied to the project; other changes Claude made stay."
        : " Any changes Claude made in the project stay as they are."
    return text
}

/// What deleting a task takes with it, for the confirmation.
func deletionWarning(_ task: AgentTask) -> String {
    if task.worktree != nil {
        return (task.status == .running ? "It is still running and will be stopped. " : "")
            + "Its transcript is removed from Optimus, and so is its own copy of the project: anything it changed there that you haven't applied to the project is lost."
    }
    return task.status == .running
        ? "It is still running and will be stopped. Its transcript is removed from Optimus; changes Claude already made in the project stay."
        : "Its transcript is removed from Optimus. Any changes Claude made in the project stay as they are."
}

// MARK: - Task list

struct TaskListColumn: View {
    @EnvironmentObject var store: AppStore
    let project: Project
    /// Several rows can be selected, to archive or delete together. The task shown alongside
    /// is the one selected by itself.
    @State private var selected: Set<UUID> = []
    @State private var pendingDelete: [AgentTask] = []
    @State private var renaming: AgentTask?

    var body: some View {
        let tasks = store.tasks(for: project.id)
        List(selection: $selected) {
            ForEach(tasks) { task in
                TaskRow(task: task)
                    .tag(task.id)
                    // Dragged onto Archive in the sidebar, the task is put away there.
                    .draggable(TaskDrag(id: task.id))
            }
        }
        .listStyle(.inset)
        // The menu for the rows that were clicked: the selection, or the one row under the pointer.
        .contextMenu(forSelectionType: UUID.self) { ids in
            menu(for: tasks.filter { ids.contains($0.id) }, among: tasks)
        }
        .onDeleteCommand { pendingDelete = tasks.filter { selected.contains($0.id) } }
        .onAppear { selected = store.selectedTaskID.map { [$0] } ?? [] }
        .onChange(of: selected) {
            if selected.count == 1 {
                store.selectedTaskID = selected.first
            } else if selected.isEmpty {
                store.selectedTaskID = nil
            }
        }
        // A task chosen from somewhere else: a notification, the status window, New Task.
        .onChange(of: store.selectedTaskID) {
            if let id = store.selectedTaskID {
                if !selected.contains(id) { selected = [id] }
            } else if !selected.isEmpty {
                selected = []
            }
        }
        .renames($renaming)
        .confirmationDialog(
            pendingDelete.count == 1 ? "Delete “\(pendingDelete[0].title)”?" : "Delete \(pendingDelete.count) tasks?",
            isPresented: Binding(get: { !pendingDelete.isEmpty }, set: { if !$0 { pendingDelete = [] } })
        ) {
            Button(pendingDelete.count == 1 ? "Delete Task" : "Delete \(pendingDelete.count) Tasks", role: .destructive) {
                for task in pendingDelete { store.deleteTask(task.id) }
                pendingDelete = []
            }
        } message: {
            Text(deletionWarning(pendingDelete))
        }
        .overlay {
            if tasks.isEmpty {
                Text("No tasks yet")
                    .foregroundStyle(.tertiary)
            }
        }
    }

    @ViewBuilder
    private func menu(for chosen: [AgentTask], among tasks: [AgentTask]) -> some View {
        if chosen.isEmpty {
            // Clicked on the empty part of the list.
            let finished = tasks.filter { $0.status == .completed }.count
            Button(finished == 0 ? "Archive Finished Tasks" : "Archive \(finished) Finished Task\(finished == 1 ? "" : "s")") {
                store.archiveFinished(in: project.id)
            }
            .disabled(finished == 0)
        } else if chosen.count == 1, let task = chosen.first {
            if task.status.isActive {
                Button("Stop") { store.stop(task.id) }
            }
            if [.stopped, .interrupted, .failed].contains(task.status), task.sessionID != nil {
                Button("Resume") { store.send("Continue where you left off.", to: task.id) }
            }
            Button("Rename…") { renaming = task }
            Button("Archive") { store.archive(task.id) }
                .disabled(!store.isAtRest(task))
            Divider()
            Button("Delete Task…", role: .destructive) { pendingDelete = [task] }
        } else {
            let resting = chosen.filter(store.isAtRest)
            if chosen.contains(where: \.status.isActive) {
                Button("Stop") { for task in chosen where task.status.isActive { store.stop(task.id) } }
            }
            Button(resting.count == chosen.count ? "Archive \(chosen.count) Tasks" : "Archive the \(resting.count) That Have Finished") {
                for task in resting { store.archive(task.id) }
            }
            .disabled(resting.isEmpty)
            Divider()
            Button("Delete \(chosen.count) Tasks…", role: .destructive) { pendingDelete = chosen }
        }
    }
}

struct TaskRow: View {
    let task: AgentTask

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            StatusGlyph(status: task.status)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(task.title)
                        .fontWeight(task.unread ? .semibold : .regular)
                        .lineLimit(1)
                    if task.continuous {
                        Image(systemName: "repeat")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .help("Continuous task")
                    }
                }
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if task.unread {
                Circle().fill(Color.accentColor).frame(width: 7, height: 7).padding(.top, 5)
            }
        }
        .padding(.vertical, 3)
    }

    private var detail: String {
        switch task.status {
        case .running: return task.activity.isEmpty ? "Working…" : task.activity
        case .queued:
            if let retry = task.retryAt, retry > Date() {
                return task.waitingOnLimit == true ? "Usage limit · resumes \(formatWhen(retry))" : "Retrying at \(formatWhen(retry))"
            }
            return task.activity.isEmpty ? "Queued" : task.activity
        default:
            let when = (task.finishedAt ?? task.updatedAt).formatted(.relative(presentation: .named))
            return "\(task.status.label) · \(when)"
        }
    }
}

// MARK: - New task

/// What the Start Task menu command runs: published by the new-task composer of the frontmost
/// window while it has something to start, so the command is dimmed everywhere else.
struct StartTaskAction {
    let run: () -> Void
}

private struct StartTaskKey: FocusedValueKey {
    typealias Value = StartTaskAction
}

extension FocusedValues {
    var startTask: StartTaskAction? {
        get { self[StartTaskKey.self] }
        set { self[StartTaskKey.self] = newValue }
    }
}

/// File > Start Task.
struct StartTaskCommand: View {
    @FocusedValue(\.startTask) private var action

    var body: some View {
        Button("Start Task") { action?.run() }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(action == nil)
    }
}

struct NewTaskView: View {
    @EnvironmentObject var store: AppStore
    let project: Project

    @State private var prompt = ""
    @State private var continuous = false
    @State private var maxIterations = 10
    @State private var budgetText = ""
    @State private var mode: PermissionMode = .acceptEdits
    @State private var model = ""
    @State private var effort = ""
    @State private var shortcuts: [LibraryItem] = []
    @State private var recall = PromptRecall()
    @State private var images: [String] = []
    /// Whether the project's folder is in a git repository, which a copy of its own depends on.
    @State private var inRepository = false
    @FocusState private var focused: Bool

    private var trimmed: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canStart: Bool { !trimmed.isEmpty || !images.isEmpty }
    private var isolate: Bool { inRepository && (store.project(project.id)?.isolateTasks ?? false) }
    /// Other tasks at work in this same folder right now.
    private var sharing: Int {
        store.tasks.filter { $0.projectID == project.id && $0.status.isActive && $0.worktree == nil && $0.isolate != true }.count
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("New task").font(.title2.weight(.semibold))
                    Text("Claude Code works on it in the background in \(project.displayPath).")
                        .foregroundStyle(.secondary)
                }

                TextEditor(text: $prompt)
                    .font(.input)
                    .focused($focused)
                    .onKeyPress(.upArrow) {
                        recall.step(older: true, text: &prompt,
                                    history: store.promptHistory(for: nil, in: project.id)) ? .handled : .ignored
                    }
                    .onKeyPress(.downArrow) {
                        recall.step(older: false, text: &prompt,
                                    history: store.promptHistory(for: nil, in: project.id)) ? .handled : .ignored
                    }
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(minHeight: 150)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.primary.opacity(0.12)))
                    .overlay(alignment: .topLeading) {
                        if prompt.isEmpty {
                            Text("Describe what you want done…")
                                .font(.input)
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 8)
                                .allowsHitTesting(false)
                        }
                    }

                AttachmentStrip(paths: $images)

                HStack(spacing: 12) {
                    AttachImageButton { images += $0 }
                    Menu {
                            Button {
                                store.showUsage()
                            } label: {
                                Label("/usage — show Claude Code usage", systemImage: "chart.bar")
                            }
                            if !shortcuts.isEmpty { Divider() }
                            ForEach(shortcuts) { item in
                                Button {
                                    prompt = "/\(item.name) " + prompt
                                } label: {
                                    Label(item.name, systemImage: item.kind.symbol)
                                }
                            }
                        } label: {
                            Label("Skills & Commands", systemImage: "wand.and.stars")
                        }
                        .fixedSize()
                        .help("Start the prompt with one of this project's skills or commands, or show usage")
                    Spacer()
                    Button {
                        start()
                    } label: {
                        Label("Start Task", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canStart)
                    .help("Start this task (⌘↩)")
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(isOn: $continuous) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Keep going until it's done")
                                Text("After each pass Optimus asks Claude to continue, until Claude reports the task complete or blocked.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if continuous {
                            VStack(alignment: .leading, spacing: 8) {
                                Stepper("Stop and check with me after \(maxIterations) passes",
                                        value: $maxIterations, in: 2...500)
                                HStack {
                                    Text("Spend limit")
                                    TextField("none", text: $budgetText)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.input)
                                        .frame(width: 90)
                                    Text("USD").foregroundStyle(.secondary)
                                }
                                Text("If a pass fails, Optimus waits and resumes the same session, up to three times.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.leading, 20)
                        }
                        Divider()
                        let earlier = store.history(for: project.id).count
                        Toggle(isOn: Binding(
                            get: { store.project(project.id)?.shareHistory ?? true },
                            set: { store.setShareHistory($0, for: project.id) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Tell Claude what earlier tasks here did")
                                Text(earlier == 0
                                     ? "Each task's closing summary is kept and handed to the next ones."
                                     : "The closing summaries of the last \(min(earlier, 8)) task\(min(earlier, 8) == 1 ? "" : "s") in this project are included.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if inRepository {
                            Divider()
                            Toggle(isOn: Binding(
                                get: { store.project(project.id)?.isolateTasks ?? false },
                                set: { store.setIsolateTasks($0, for: project.id) }
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Work in a copy of the project")
                                    Text("The task gets its own copy of the files as they are now, so it can't collide with other tasks or with your own edits. You review what it changed and apply it to the project when you're ready. Files git ignores, such as build output and installed packages, aren't copied.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if sharing > 0, !isolate {
                                        Label("\(sharing == 1 ? "Another task is" : "\(sharing) other tasks are") working in this folder right now. Turn this on to keep them out of each other's way.",
                                              systemImage: "exclamationmark.triangle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.orange)
                                    }
                                }
                            }
                        }
                        Divider()
                        Picker("Permissions", selection: $mode) {
                            ForEach(PermissionMode.allCases) { Text($0.label).tag($0) }
                        }
                        Text(mode.help)
                            .font(.caption)
                            .foregroundStyle(mode == .bypassPermissions ? Color.orange : Color.secondary)
                        Picker("Model", selection: $model) {
                            ForEach(modelChoices, id: \.id) { Text($0.label).tag($0.id) }
                        }
                        Picker("Effort", selection: $effort) {
                            ForEach(Effort.choices, id: \.id) { Text($0.label).tag($0.id) }
                        }
                        Text("How hard Claude thinks before answering. Lower is quicker and cheaper; use it for small chores.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Divider()
                        ToolAccessSection(projectID: project.id)
                    }
                    .padding(6)
                }
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .onAppear {
            mode = Preferences.permissionMode
            model = Preferences.model
            effort = Preferences.effort
            prompt = store.promptDrafts[project.id] ?? ""
            focused = true
            loadShortcuts()
        }
        .task(id: project.path) {
            let path = project.path
            inRepository = await Task.detached { Git.location(of: path) != nil }.value
        }
        // A choice is kept as soon as it is made, not only once a task is started with it.
        // Showing the composer fills these in from what was last chosen, which is not a choice:
        // it must not rewrite this project's own defaults, which its schedules run with.
        .onChange(of: mode) { if mode != Preferences.permissionMode { store.rememberChoices(mode: mode, in: project.id) } }
        .onChange(of: model) { if model != Preferences.model { store.rememberChoices(model: model, in: project.id) } }
        .onChange(of: effort) { if effort != Preferences.effort { store.rememberChoices(effort: effort, in: project.id) } }
        .onChange(of: prompt) { store.promptDrafts[project.id] = prompt.isEmpty ? nil : prompt }
        .pastesImages(when: focused) { images += $0 }
        // File > Start Task (⌘↩) runs this while there is something to start.
        .focusedSceneValue(\.startTask, canStart ? StartTaskAction(run: start) : nil)
    }

    private func loadShortcuts() {
        var items: [LibraryItem] = []
        var bases = [Library.userBase]
        if !project.isGlobal { bases.insert(project.url.appendingPathComponent(".claude"), at: 0) }
        for base in bases {
            items += Library.list(.skill, base: base) + Library.list(.command, base: base)
        }
        var seen = Set<String>()
        shortcuts = items.filter { seen.insert($0.name).inserted }
    }

    private func start() {
        if AppStore.isUsageCommand(trimmed) {
            prompt = ""
            store.showUsage()
            return
        }
        guard !trimmed.isEmpty || !images.isEmpty else { return }
        let text = trimmed.isEmpty ? "Take a look at the attached image\(images.count == 1 ? "" : "s")." : trimmed
        store.rememberChoices(mode: mode, model: model, effort: effort, in: project.id)
        let budget = Double(budgetText.replacingOccurrences(of: "$", with: "").trimmingCharacters(in: .whitespaces))
        let id = store.createTask(projectID: project.id, prompt: text, continuous: continuous,
                                  maxIterations: maxIterations, permissionMode: mode, model: model, effort: effort,
                                  budgetUSD: continuous ? budget.flatMap { $0 > 0 ? $0 : nil } : nil,
                                  images: images, isolate: isolate)
        prompt = ""
        // Dropped here too: this view is replaced by the task before it can react to the empty prompt.
        store.promptDrafts[project.id] = nil
        images = []
        recall.reset()
        store.selectedTaskID = id
    }
}

// MARK: - Tool permissions

/// Shown when a pass was refused tools because nobody was there to approve them.
struct BlockedToolsBanner: View {
    @EnvironmentObject var store: AppStore
    let taskID: UUID
    let tools: [String]

    private var servers: [String] {
        var seen: [String] = []
        for tool in tools {
            if let server = ToolRule.server(of: tool), !seen.contains(server) { seen.append(server) }
        }
        return seen
    }

    var body: some View {
        if !tools.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label("Claude was blocked from \(tools.count == 1 ? "a tool" : "\(tools.count) tools") it needed",
                      systemImage: "lock.fill")
                    .font(.callout.weight(.semibold))
                Text(tools.map(ToolRule.label).joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text("Background tasks can't stop to ask, so tools have to be allowed ahead of time. This applies to every task in this project.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    if !servers.isEmpty {
                        Button("Allow All \(servers.joined(separator: " and ")) Tools & Retry") {
                            let builtIn = tools.filter { ToolRule.server(of: $0) == nil }
                            store.allow(servers.map { "mcp__\($0)" } + builtIn, andRetry: taskID)
                        }
                        .buttonStyle(.borderedProminent)
                        .help("Claude won't be blocked again by any tool from \(servers.joined(separator: ", ")) in this project")
                        Button(tools.count == 1 ? "Only This Tool" : "Only These Tools") {
                            store.allow(tools, andRetry: taskID)
                        }
                        .help("You may be asked again when Claude needs a different tool")
                    } else {
                        Button(tools.count == 1 ? "Allow This Tool & Retry" : "Allow These Tools & Retry") {
                            store.allow(tools, andRetry: taskID)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.12))
            .overlay(alignment: .top) { Divider() }
        }
    }
}

/// Shown while a running task waits to be told whether it may use a tool.
struct ApprovalBanner: View {
    @EnvironmentObject var store: AppStore
    let taskID: UUID
    let request: ApprovalRequest
    let deadline: Date?

    private var title: String {
        switch request.tool {
        case "ExitPlanMode": return "Claude has a plan and is asking to carry it out"
        case "Bash": return "Claude is asking to run a command"
        default: return "Claude is asking to use \(ToolRule.label(request.tool))"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: "questionmark.circle.fill")
                .font(.callout.weight(.semibold))
            if !request.summary.isEmpty {
                Text(request.summary)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            }
            HStack(spacing: 4) {
                if let reason = request.reason, !reason.isEmpty { Text(reason + ".") }
                if let deadline {
                    Text("The task is waiting. Unanswered, this is refused at \(deadline.formatted(date: .omitted, time: .shortened)) and it carries on.")
                } else {
                    Text("The task waits until you answer.")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            HStack {
                Button("Allow") { store.answerApproval(taskID, allow: true) }
                    .buttonStyle(.borderedProminent)
                    .help("Let it go ahead this once")
                if request.server != nil {
                    Button("Always Allow This Tool") { store.answerApproval(taskID, allow: true, always: true) }
                        .help("Allow it now and in every later task in this project")
                } else if request.suggestions != nil, request.tool != "ExitPlanMode" {
                    Button("Allow and Don't Ask Again") { store.answerApproval(taskID, allow: true, always: true) }
                        .help("Allow this, and the same thing again without asking, for as long as this task's Claude Code process stays open")
                }
                Button("Deny") { store.answerApproval(taskID, allow: false) }
                    .help("Refuse it. Claude is told you said no and carries on without it.")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.blue.opacity(0.12))
        .overlay(alignment: .top) { Divider() }
    }
}

/// Shown when shell commands were refused: the fix is a looser permission mode, not a tool rule.
struct RefusedCommandsBanner: View {
    @EnvironmentObject var store: AppStore
    let taskID: UUID
    let count: Int
    let mode: PermissionMode

    var body: some View {
        if count > 0 && mode != .bypassPermissions {
            VStack(alignment: .leading, spacing: 8) {
                Label("\(count) command\(count == 1 ? " was" : "s were") refused by the “\(mode.label)” mode",
                      systemImage: "terminal")
                    .font(.callout.weight(.semibold))
                Text("This mode approves file edits but not shell commands it can't verify as read-only. Auto lets Claude Code judge each action; Bypass runs everything unchecked, including destructive commands.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    if mode != .auto {
                        Button("Switch to Auto & Retry") {
                            store.setPermissionMode(.auto, for: taskID, retry: true)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button("Bypass Permissions & Retry") {
                        store.setPermissionMode(.bypassPermissions, for: taskID, retry: true)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.12))
            .overlay(alignment: .top) { Divider() }
        }
    }
}

/// Lets the user approve MCP servers ahead of time, so background tasks aren't blocked mid-run.
struct ToolAccessSection: View {
    @EnvironmentObject var store: AppStore
    let projectID: UUID

    var body: some View {
        let project = store.project(projectID)
        let allowed = project?.allowedTools ?? []
        let servers = project?.knownServers ?? []
        let allowedServers = servers.filter { allowed.contains("mcp__\($0)") }
        let toolRules = allowed.filter { rule in !servers.contains { rule == "mcp__\($0)" } }

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("MCP servers tasks may use")
                Spacer()
                if servers.isEmpty {
                    Text("Listed after the first task runs").foregroundStyle(.secondary)
                } else {
                    Menu(allowedServers.isEmpty ? "None" : "\(allowedServers.count) of \(servers.count)") {
                        ForEach(servers, id: \.self) { server in
                            Toggle(server.replacingOccurrences(of: "_", with: " "), isOn: Binding(
                                get: { allowed.contains("mcp__\(server)") },
                                set: { store.setServer(server, allowed: $0, in: projectID) }))
                        }
                        Divider()
                        Button("Allow All") {
                            for server in servers { store.setServer(server, allowed: true, in: projectID) }
                        }
                        Button("Allow None") {
                            for server in servers { store.setServer(server, allowed: false, in: projectID) }
                        }
                    }
                    .fixedSize()
                }
            }
            if !toolRules.isEmpty {
                HStack {
                    Text("Individually allowed tools")
                    Spacer()
                    Menu("\(toolRules.count)") {
                        ForEach(toolRules, id: \.self) { rule in
                            Button("Remove \(ToolRule.label(rule))") {
                                store.removeAllowedTool(rule, from: projectID)
                            }
                        }
                    }
                    .fixedSize()
                }
            }
            Text("An allowed server can read and change things without asking, in every task in this project.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Shell-style recall of earlier prompts: Up steps back through them, Down steps forward and
/// finally returns to whatever was being typed.
struct PromptRecall {
    private var index: Int?
    private var draft = ""

    /// Returns true if the key was used. Arrow keys keep their normal meaning while the user is
    /// editing multi-line text that didn't come from the history.
    mutating func step(older: Bool, text: inout String, history: [String]) -> Bool {
        // Editing a recalled prompt turns it into a draft of its own.
        if let current = index, !(current < history.count && history[current] == text) { index = nil }
        if older {
            guard !history.isEmpty, index != nil || !text.contains("\n") else { return false }
            let next = (index ?? -1) + 1
            guard next < history.count else { return true }
            if index == nil { draft = text }
            index = next
            text = history[next]
            return true
        }
        guard let current = index else { return false }
        if current == 0 {
            index = nil
            text = draft
        } else {
            index = current - 1
            text = history[current - 1]
        }
        return true
    }

    mutating func reset() {
        index = nil
        draft = ""
    }
}

// MARK: - Task detail

struct TaskDetailView: View {
    @EnvironmentObject var store: AppStore
    let task: AgentTask

    @State private var reply = ""
    @State private var confirmDelete = false
    @State private var recall = PromptRecall()
    @State private var images: [String] = []
    @State private var showingChanges = false
    @State private var renaming: AgentTask?
    @State private var editingPasses = false
    @State private var passes = 10
    @State private var budgetText = ""
    @FocusState private var replyFocused: Bool

    /// Whether there is anything to compare the task's files against.
    private var tracksChanges: Bool { task.worktree != nil || task.start != nil }

    private var trimmedReply: String { reply.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if showingChanges, tracksChanges {
                ChangesView(task: task)
            } else {
                TranscriptView(events: store.transcripts[task.id] ?? [], isRunning: task.status == .running,
                               activity: task.activity)
                    .environment(\.fullToolResult) { [id = task.id] toolUse in
                        await AppStore.shared.fullResult(of: toolUse, in: id)
                    }
            }
            // Shown while the task is still running too: the retry message queues behind the current pass.
            // and they step aside once a message is waiting, so a retry can't be queued twice.
            if task.isArchived {
                // An archived task is a record to read: it is put back before it is given more to do.
                Divider()
                archivedBar
            } else {
                if let request = store.approvals[task.id] {
                    ApprovalBanner(taskID: task.id, request: request, deadline: store.approvalDeadline(for: task.id))
                }
                if !task.pendingPrompts.contains(where: { !$0.auto }) {
                    BlockedToolsBanner(taskID: task.id, tools: store.blockedTools(for: task.id))
                    RefusedCommandsBanner(taskID: task.id, count: store.refusedCommandCount(for: task.id),
                                          mode: task.permissionMode)
                }
                Divider()
                composer
            }
        }
        .onAppear { store.markRead(task.id) }
        .task(id: task.id) { await store.loadTranscript(task.id) }
        .onChange(of: task.unread) { store.markRead(task.id) }
        .renames($renaming)
        .confirmationDialog("Delete this task?", isPresented: $confirmDelete) {
            Button("Delete Task", role: .destructive) { store.deleteTask(task.id) }
        } message: {
            Text(deletionWarning(task))
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(task.title).font(.headline).lineLimit(1)
                Spacer(minLength: 8)

                if tracksChanges {
                    Picker("Show", selection: $showingChanges) {
                        Text("Transcript").tag(false)
                        Text("Changes").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .help(task.worktree == nil ? "What Claude said and did, or the files it changed"
                          : "What Claude said and did, or the files it changed in its own copy of the project")
                }

                if task.status.isActive {
                    Button {
                        store.stop(task.id)
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    // Esc stops the task on screen, as it interrupts Claude Code in a terminal.
                    .keyboardShortcut(.cancelAction)
                    .help("Stop this task (Esc). You can resume it afterwards.")
                } else if [.stopped, .interrupted, .failed].contains(task.status), task.sessionID != nil, !task.isArchived {
                    Button {
                        store.send("Continue where you left off.", to: task.id)
                    } label: {
                        Label("Resume", systemImage: "play.fill")
                    }
                }

                Menu {
                    Button("Open Session in Terminal") { store.openInTerminal(task.id) }
                        .disabled(task.sessionID == nil || task.status == .running)
                    if let sid = task.sessionID {
                        Button("Copy Session ID") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(sid, forType: .string)
                        }
                    }
                    Divider()
                    Button("Rename…") { renaming = task }
                    if task.isArchived {
                        Button("Restore to Project") { store.unarchive(task.id) }
                    } else {
                        Button("Archive") { store.archive(task.id) }
                            .disabled(!store.isAtRest(task))
                    }
                    Button("Delete Task…", role: .destructive) { confirmDelete = true }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            // In a narrow window the less telling figures step aside rather than wrap.
            ViewThatFits(in: .horizontal) {
                details(compact: false)
                details(compact: true)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func details(compact: Bool) -> some View {
        HStack(spacing: 8) {
            StatusPill(status: task.status)
            Button {
                passes = task.maxIterations
                budgetText = task.budgetUSD.map { String(format: "%.2f", $0) } ?? ""
                editingPasses = true
            } label: {
                Label(task.continuous ? "Pass \(task.iteration + 1) of \(task.maxIterations)" : (compact ? "" : "One pass"),
                      systemImage: "repeat")
            }
            .controlSize(.small)
            .fixedSize()
            .disabled(task.isArchived)
            .help(task.continuous ? "Keeps going until it's done. Click to change its limits."
                  : "Stops after each pass. Click to have it keep going until it's done.")
            .popover(isPresented: $editingPasses, arrowEdge: .bottom) { passesPopover }
            if task.worktree != nil || task.isolate == true {
                Label(compact ? "" : "Own copy", systemImage: "square.on.square")
                    .help(task.worktree.map { "Works in a copy of the project, on the branch \($0.branch). See Changes to apply what it did." }
                          ?? "Works in a copy of the project")
            }
            Menu {
                Picker("Permissions", selection: Binding(
                    get: { task.permissionMode },
                    set: { store.setPermissionMode($0, for: task.id) }
                )) {
                    ForEach(PermissionMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Label(task.permissionMode.label, systemImage: "lock.shield")
            }
            .menuStyle(.button)
            .controlSize(.small)
            .fixedSize()
            .disabled(task.isArchived)
            .help("Permission mode. A change applies from the next pass or message.")
            Menu {
                Picker("Effort", selection: Binding(
                    get: { task.effort ?? "" },
                    set: { store.setEffort($0, for: task.id) }
                )) {
                    ForEach(Effort.choices, id: \.id) { Text($0.label).tag($0.id) }
                }
                .pickerStyle(.inline)
            } label: {
                Label(task.effort == nil ? "Effort" : Effort.label(task.effort), systemImage: "gauge.with.dots.needle.33percent")
            }
            .menuStyle(.button)
            .controlSize(.small)
            .fixedSize()
            .disabled(task.isArchived)
            .help("Reasoning effort. Lower is quicker and cheaper. A change applies from the next pass or message.")
            Menu {
                Picker("Model", selection: Binding(
                    get: { task.model },
                    set: { store.setModel($0, for: task.id) }
                )) {
                    ForEach(modelChoices, id: \.id) { Text($0.label).tag($0.id) }
                    // A model set some other way (a schedule, an older build) is still shown.
                    if !modelChoices.contains(where: { $0.id == task.model }) { Text(task.model).tag(task.model) }
                }
                .pickerStyle(.inline)
            } label: {
                Label(task.model.isEmpty ? "Model" : (modelChoices.first { $0.id == task.model }?.label ?? task.model),
                      systemImage: "cpu")
            }
            .menuStyle(.button)
            .controlSize(.small)
            .fixedSize()
            .disabled(task.isArchived)
            .help("Model. A change applies from the next pass or message.")
            if task.turns > 0, !compact { Text(task.turns == 1 ? "1 turn" : "\(task.turns) turns") }
            if let context = task.contextTokens, context > 0 {
                Text(compact ? formatTokens(context) : "\(formatTokens(context)) context")
                    .foregroundStyle(context > 200_000 ? Color.orange : Color.secondary)
                    .help("How much conversation every step of this task re-reads. Smaller is cheaper and faster. Optimus compacts it automatically past the limit in Settings; /clear empties it.")
            }
            if task.costUSD > 0 {
                Text(task.budgetUSD.map { "\(formatCost(task.costUSD)) of \(formatCost($0))" }
                     ?? formatCost(task.costUSD))
            }
            if task.status == .running, let started = task.startedAt {
                Text(started, style: .timer).monospacedDigit()
            }
        }
        .lineLimit(1)
    }

    /// Whether the task keeps going by itself, and its limits, changeable while it runs.
    private var passesPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Keep going until it's done", isOn: Binding(
                get: { task.continuous },
                set: { store.setContinuous($0, passes: passes, budget: budget, for: task.id) }))
            Text(task.continuous
                 ? "After each pass Optimus asks Claude to continue, until Claude reports the task complete or blocked."
                 : "Claude stops after each pass and waits for your next message.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if task.continuous {
                Stepper("Stop and check with me after \(passes) passes", value: $passes, in: max(2, task.iteration + 1)...500)
                    .onChange(of: passes) { store.setContinuous(true, passes: passes, budget: budget, for: task.id) }
                HStack {
                    Text("Spend limit")
                    TextField("none", text: $budgetText)
                        .textFieldStyle(.roundedBorder)
                        .font(.input)
                        .frame(width: 90)
                        .onChange(of: budgetText) { store.setContinuous(true, passes: passes, budget: budget, for: task.id) }
                    Text("USD").foregroundStyle(.secondary)
                }
                if task.costUSD > 0 {
                    Text("\(formatCost(task.costUSD)) spent so far.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(width: 320)
    }

    private var budget: Double? {
        Double(budgetText.replacingOccurrences(of: "$", with: "").trimmingCharacters(in: .whitespaces))
    }

    private var archivedBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "archivebox").foregroundStyle(.secondary)
            Text("Archived\(task.archivedAt.map { " \($0.formatted(.relative(presentation: .named)))" } ?? ""). Restore it to \(store.project(task.projectID)?.name ?? "its project") to carry on with it.")
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer()
            Button("Restore") { store.unarchive(task.id) }
                .help("Put this task back in its project's list")
        }
        .padding(12)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            queuedMessages
            AttachmentStrip(paths: $images)
            composerRow
        }
        .padding(12)
        .pastesImages(when: replyFocused) { images += $0 }
    }

    /// The messages waiting their turn, each of which can be taken back.
    @ViewBuilder
    private var queuedMessages: some View {
        let waiting = Array(task.pendingPrompts.enumerated()).filter { !$0.element.auto }
        if !waiting.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(task.status == .running ? "Queued for when this pass ends" : "Queued")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                ForEach(waiting, id: \.offset) { index, prompt in
                    HStack(spacing: 6) {
                        Image(systemName: "clock").foregroundStyle(.secondary)
                        Text(prompt.text.split(whereSeparator: \.isNewline).joined(separator: " "))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if let count = prompt.images?.count, count > 0 {
                            Label("\(count)", systemImage: "photo").foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Button {
                            // Back into the message box to change, ahead of anything being typed.
                            if let taken = store.cancelPending(at: index, in: task.id) {
                                reply = taken.text + (reply.isEmpty ? "" : "\n" + reply)
                                images = (taken.images ?? []) + images
                                replyFocused = true
                            }
                        } label: {
                            Image(systemName: "pencil")
                        }
                        .help("Take this message back to change it")
                        .accessibilityLabel("Edit queued message")
                        Button {
                            if let taken = store.cancelPending(at: index, in: task.id) {
                                ImageAttachment.remove(taken.images ?? [])
                            }
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .help("Don't send this message")
                        .accessibilityLabel("Remove queued message")
                    }
                    .buttonStyle(.borderless)
                    .font(.callout)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    private var composerRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            AttachImageButton { images += $0 }
                .font(.title3)
                .padding(.bottom, 5)

            TextField(task.status == .running ? "Queue a message for when this pass ends…" : "Send a follow-up…",
                      text: $reply, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.input)
                .focused($replyFocused)
                .lineLimit(2...6)
                .padding(8)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.12)))
                .onSubmit(sendReply)
                // Claude Code takes a few seconds to start; begin as soon as a message is under way.
                .onChange(of: reply) { old, new in
                    if old.isEmpty, !new.isEmpty { store.prewarm(task.id) }
                }
                .onKeyPress(.upArrow) { recallPrompt(older: true) }
                .onKeyPress(.downArrow) { recallPrompt(older: false) }
                .help("Press ↑ to bring back an earlier prompt")

            if task.status.isActive {
                Button {
                    store.stop(task.id)
                } label: {
                    Image(systemName: "stop.circle.fill").font(.title2)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.red)
                .help("Stop this task (Esc)")
            }

            Button(action: sendReply) {
                Image(systemName: "arrow.up.circle.fill").font(.title2)
            }
            .buttonStyle(.borderless)
            .disabled(trimmedReply.isEmpty && images.isEmpty)
            .help(task.status == .running ? "Queue this message for when the current pass ends" : "Send")
        }
    }

    private func recallPrompt(older: Bool) -> KeyPress.Result {
        let history = store.promptHistory(for: task.id, in: task.projectID)
        return recall.step(older: older, text: &reply, history: history) ? .handled : .ignored
    }

    private func sendReply() {
        if AppStore.isUsageCommand(trimmedReply) {
            reply = ""
            store.showUsage()
            return
        }
        if let stopping = AppStore.clearCommand(trimmedReply) {
            reply = ""
            recall.reset()
            store.clearHistory(task.id, stopping: stopping)
            return
        }
        guard !trimmedReply.isEmpty || !images.isEmpty else { return }
        let text = trimmedReply.isEmpty ? "Take a look at the attached image\(images.count == 1 ? "" : "s")." : trimmedReply
        store.send(text, to: task.id, images: images)
        reply = ""
        images = []
        recall.reset()
    }
}
