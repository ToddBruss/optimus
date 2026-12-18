import AppKit
import SwiftUI

struct ProjectView: View {
    @EnvironmentObject var store: AppStore
    let project: Project

    private var selectedTask: AgentTask? {
        guard let id = store.selectedTaskID else { return nil }
        return store.tasks.first { $0.id == id && $0.projectID == project.id }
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

// MARK: - Task list

struct TaskListColumn: View {
    @EnvironmentObject var store: AppStore
    let project: Project
    @State private var pendingDelete: AgentTask?

    var body: some View {
        let tasks = store.tasks(for: project.id)
        List(selection: $store.selectedTaskID) {
            ForEach(tasks) { task in
                TaskRow(task: task)
                    .tag(task.id)
                    .contextMenu {
                        if task.status.isActive {
                            Button("Stop") { store.stop(task.id) }
                        }
                        if [.stopped, .interrupted, .failed].contains(task.status), task.sessionID != nil {
                            Button("Resume") { store.send("Continue where you left off.", to: task.id) }
                        }
                        Divider()
                        Button("Delete Task…", role: .destructive) { pendingDelete = task }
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
            Text(pendingDelete?.status == .running
                 ? "It is still running and will be stopped. Its transcript is removed from Optimus; changes Claude already made in the project stay."
                 : "Its transcript is removed from Optimus. Any changes Claude made in the project stay as they are.")
        }
        .overlay {
            if tasks.isEmpty {
                Text("No tasks yet")
                    .foregroundStyle(.tertiary)
            }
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
                return "Retrying at \(retry.formatted(date: .omitted, time: .shortened))"
            }
            return "Queued"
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
    @FocusState private var focused: Bool

    private var trimmed: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canStart: Bool { !trimmed.isEmpty || !images.isEmpty }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("New task").font(.title2.weight(.semibold))
                    Text("Claude Code works on it in the background in \(project.displayPath).")
                        .foregroundStyle(.secondary)
                }

                TextEditor(text: $prompt)
                    .font(.body)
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
                                        .frame(width: 80)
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
        // A choice is kept as soon as it is made, not only once a task is started with it.
        .onChange(of: mode) { store.rememberChoices(mode: mode, in: project.id) }
        .onChange(of: model) { store.rememberChoices(model: model, in: project.id) }
        .onChange(of: effort) { store.rememberChoices(effort: effort, in: project.id) }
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
                                  images: images)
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
    @FocusState private var replyFocused: Bool

    private var trimmedReply: String { reply.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            TranscriptView(events: store.transcripts[task.id] ?? [], isRunning: task.status == .running,
                           activity: task.activity)
            // Shown while the task is still running too: the retry message queues behind the current pass.
            // and they step aside once a message is waiting, so a retry can't be queued twice.
            if !task.pendingPrompts.contains(where: { !$0.auto }) {
                BlockedToolsBanner(taskID: task.id, tools: store.blockedTools(for: task.id))
                RefusedCommandsBanner(taskID: task.id, count: store.refusedCommandCount(for: task.id),
                                      mode: task.permissionMode)
            }
            Divider()
            composer
        }
        .onAppear {
            store.ensureTranscript(task.id)
            store.markRead(task.id)
        }
        .onChange(of: task.unread) { store.markRead(task.id) }
        .confirmationDialog("Delete this task?", isPresented: $confirmDelete) {
            Button("Delete Task", role: .destructive) { store.deleteTask(task.id) }
        } message: {
            Text(task.status == .running
                 ? "It is still running and will be stopped. Its transcript is removed from Optimus; changes Claude already made in the project stay."
                 : "Its transcript is removed from Optimus. Any changes Claude made in the project stay as they are.")
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(task.title).font(.headline).lineLimit(1)
                HStack(spacing: 8) {
                    StatusPill(status: task.status)
                    if task.continuous {
                        Label("Pass \(task.iteration + 1) of \(task.maxIterations)", systemImage: "repeat")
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
                    .help("Reasoning effort. Lower is quicker and cheaper. A change applies from the next pass or message.")
                    if !task.model.isEmpty { Text(task.model.capitalized) }
                    if task.turns > 0 { Text(task.turns == 1 ? "1 turn" : "\(task.turns) turns") }
                    if let context = task.contextTokens, context > 0 {
                        Text("\(formatTokens(context)) context")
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
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()

            if task.status.isActive {
                Button {
                    store.stop(task.id)
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                // Esc stops the task on screen, as it interrupts Claude Code in a terminal.
                .keyboardShortcut(.cancelAction)
                .help("Stop this task (Esc). You can resume it afterwards.")
            } else if [.stopped, .interrupted, .failed].contains(task.status), task.sessionID != nil {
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
                Button("Delete Task…", role: .destructive) { confirmDelete = true }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            AttachmentStrip(paths: $images)
            composerRow
        }
        .padding(12)
        .pastesImages(when: replyFocused) { images += $0 }
        .overlay(alignment: .topLeading) {
            let waiting = task.pendingPrompts.filter { !$0.auto }.count
            if waiting > 0 {
                Text("\(waiting) message\(waiting == 1 ? "" : "s") queued")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 14)
                    .offset(y: -2)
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
                .focused($replyFocused)
                .lineLimit(1...6)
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
