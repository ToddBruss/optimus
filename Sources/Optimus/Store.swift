import AppKit
import Combine
import Darwin
import Foundation
import UserNotifications

/// Bookkeeping for a run whose log file is being followed.
private struct TailState {
    var runIndex: Int
    var offset: UInt64 = 0
    var buffer = Data()
    /// True when this app instance launched the process; false when it was adopted after a relaunch.
    var ownChild = false
    var result: ResultInfo?
    var stopRequested = false
    var stopRequestedAt: Date?
    /// The stop was a polite interrupt; the process is still open and may yet need ending.
    var interrupted = false
}

/// A Claude Code process kept open after a pass so the next message skips its start-up.
private struct LiveProcess {
    var pid: pid_t
    /// The write end of its input. Closing it lets the process finish what it is doing and exit.
    var input: FileHandle
    /// The settings it was launched with. A message needing different ones starts a new process.
    var signature: String
    var logPath: String
    /// Where the next run's output will begin in the log.
    var nextOffset: UInt64 = 0
    var idleSince: Date?
    /// Started ahead of its first message and not yet given one.
    var unused = false
}

@MainActor
final class AppStore: ObservableObject {
    static let shared = AppStore()

    static let completeMarker = "OPTIMUS_COMPLETE"
    static let blockedMarker = "OPTIMUS_BLOCKED"

    @Published var projects: [Project] = [] { didSet { dirty = true } }
    @Published var tasks: [AgentTask] = [] { didSet { dirty = true } }
    @Published var schedules: [Schedule] = [] { didSet { dirty = true } }
    @Published var settings = AppSettings() {
        didSet {
            dirty = true
            if settings.claudePath != oldValue.claudePath { cachedClaudePath = nil; claudeMissingSince = nil }
        }
    }

    /// Asks whichever view can to bring the main window forward (it may have been closed).
    let showMainWindow = PassthroughSubject<Void, Never>()
    /// Usage credits on the account, as Claude Code last reported them.
    @Published var credits: UsageCredits? = UsageService.credits()
    private var creditsRefreshing = false
    /// The last answers the Usage page got, so it opens with something to show.
    @Published var usageReport: String?
    var usageAccount: AccountInfo?
    var usageModels: [ModelTotals] = []

    /// Updates the credit figures. With `fetch`, Claude Code is asked for /usage first (which
    /// costs nothing and makes it re-check the account); without, the saved figures are re-read.
    func refreshCredits(fetch: Bool = true) {
        guard !creditsRefreshing else { return }
        let claude = fetch ? resolveClaudePath() : nil
        let directory = supportDir
        let environment = Self.childEnvironment()
        creditsRefreshing = true
        Task.detached {
            let report = claude.flatMap { UsageService.report(claude: $0, directory: directory, environment: environment) }
            let credits = UsageService.credits()
            await MainActor.run {
                if let report { AppStore.shared.usageReport = report }
                if AppStore.shared.credits != credits { AppStore.shared.credits = credits }
                AppStore.shared.creditsRefreshing = false
            }
        }
    }

    /// Fired whenever the user asks for usage, so an already-open Usage page refreshes.
    let usageRequested = PassthroughSubject<Void, Never>()

    /// Shows Claude Code's usage report. Typing /usage in a message box lands here too.
    func showUsage() {
        selection = .usage
        showMainWindow.send()
        usageRequested.send()
    }

    /// True for input that should open the Usage page rather than be sent to a task.
    static func isUsageCommand(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "/usage"
    }

    /// What `/clear` or `/clear stop` asks for, or nil for anything else.
    /// The value says whether to stop the task as well.
    static func clearCommand(_ text: String) -> Bool? {
        let words = text.lowercased().split(whereSeparator: \.isWhitespace)
        if words == ["/clear"] { return false }
        if words == ["/clear", "stop"] { return true }
        return nil
    }

    /// Prompts typed but not yet started, per project, so switching views doesn't lose them.
    var promptDrafts: [UUID: String] = [:]

    @Published var transcripts: [UUID: [TranscriptEvent]] = [:]
    @Published var selection: SidebarItem? = .activity
    @Published var selectedTaskID: UUID?
    @Published var alert: String?

    /// Where Optimus keeps its database, logs and attachments.
    nonisolated static let supportFolder: URL = {
        if let override = ProcessInfo.processInfo.environment["OPTIMUS_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Optimus")
    }()

    let supportDir: URL
    /// The JSON file used before the move to SQLite; imported once, then kept as a backup.
    private var legacyStateURL: URL { supportDir.appendingPathComponent("state.json") }
    private var databaseURL: URL { supportDir.appendingPathComponent("optimus.db") }
    private var database: Database?
    /// What each table held after the last save, so only changed rows are written.
    private var savedRows: [String: [String: String]] = [:]
    private var logsDir: URL { supportDir.appendingPathComponent("logs") }

    private var tails: [UUID: TailState] = [:]
    private var dirty = false
    /// Tasks to clear as soon as their running pass has stopped.
    private var clearWhenStopped: Set<UUID> = []
    /// Processes held open between passes, by task.
    private var live: [UUID: LiveProcess] = [:]
    private let inputQueue = DispatchQueue(label: "dev.optimus.task-input")
    /// How long an idle process is kept before it is let go.
    private static let idleLimit: TimeInterval = 600
    /// Set when loading corrected saved data, so the correction is written back.
    private var repairedOnLoad = false
    private var timer: Timer?
    private var reader: Timer?
    private var tickCount = 0
    private var cachedClaudePath: String?
    /// When the last search for claude came up empty, so a missing install isn't re-probed constantly.
    private var claudeMissingSince: Date?
    /// Children of ours that were told to stop after their task was deleted; reaped as they exit.
    private var orphans: [pid_t] = []
    private var activityToken: NSObjectProtocol?
    private var activityKeepsAwake = false

    // MARK: - Lifecycle

    private init() {
        let fm = FileManager.default
        supportDir = Self.supportFolder
        try? fm.createDirectory(at: logsDir, withIntermediateDirectories: true)

        load()
        ensureGlobalProject()
        recoverRunningTasks()
        dirty = repairedOnLoad

        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        // Output from running tasks is picked up more often than the housekeeping above needs.
        let reader = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.readRunning() }
        }
        RunLoop.main.add(reader, forMode: .common)
        self.reader = reader

        requestNotificationPermission()
        DispatchQueue.main.async { [weak self] in self?.refreshCredits() }
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private func load() {
        do {
            database = try Database(url: databaseURL)
        } catch {
            alert = "Optimus could not open its database, so nothing will be saved this session. \(error.localizedDescription)"
            return
        }
        guard let database else { return }

        var unreadable = 0
        func decodeAll<T: Decodable>(_ table: String, as type: T.Type) -> [T] {
            let rows = (try? database.records(in: table)) ?? []
            var known: [String: String] = [:]
            var values: [T] = []
            for row in rows {
                // A damaged row is skipped rather than losing everything. It is also kept out of
                // `savedRows`, so the next save neither rewrites nor deletes it.
                guard let value = try? Self.decoder.decode(type, from: row.body) else { unreadable += 1; continue }
                known[row.id] = String(decoding: row.body, as: UTF8.self)
                values.append(value)
            }
            savedRows[table] = known
            return values
        }
        projects = decodeAll("projects", as: Project.self)
        tasks = decodeAll("tasks", as: AgentTask.self).sorted { $0.createdAt < $1.createdAt }
        for index in tasks.indices where tasks[index].repairRunCosts() { repairedOnLoad = true }
        schedules = decodeAll("schedules", as: Schedule.self)
        if let stored = decodeAll("settings", as: AppSettings.self).first { settings = stored }
        if unreadable > 0 {
            alert = "\(unreadable) saved record\(unreadable == 1 ? "" : "s") could not be read and \(unreadable == 1 ? "was" : "were") skipped. \(unreadable == 1 ? "It is" : "They are") still in the database file."
        }

        importLegacyStateIfNeeded()
    }

    /// One-time move from state.json to the database. The JSON file is renamed, not deleted.
    private func importLegacyStateIfNeeded() {
        let fm = FileManager.default
        guard projects.isEmpty, tasks.isEmpty, schedules.isEmpty,
              let data = try? Data(contentsOf: legacyStateURL) else { return }
        do {
            let state = try Self.decoder.decode(PersistedState.self, from: data)
            projects = state.projects
            tasks = state.tasks
            schedules = state.schedules
            settings = state.settings
            saveNow()
            try? fm.moveItem(at: legacyStateURL, to: supportDir.appendingPathComponent("state.json.imported"))
        } catch {
            let backup = supportDir.appendingPathComponent("state-unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? fm.copyItem(at: legacyStateURL, to: backup)
            alert = "Optimus could not read its earlier saved state and started fresh. The old file was kept at \(backup.path)."
        }
    }

    func saveNow() {
        guard let database else { return }
        do {
            try database.transaction {
                try sync("projects", projects.map { ($0.id.uuidString, $0) }) { project, body in
                    try database.run("""
                        INSERT INTO projects (id, name, body) VALUES (?, ?, ?)
                        ON CONFLICT(id) DO UPDATE SET name = excluded.name, body = excluded.body
                        """, [project.id.uuidString, project.name, body])
                }
                try sync("tasks", tasks.map { ($0.id.uuidString, $0) }) { task, body in
                    try database.run("""
                        INSERT INTO tasks (id, project_id, title, status, created_at, updated_at, body)
                        VALUES (?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT(id) DO UPDATE SET project_id = excluded.project_id, title = excluded.title,
                            status = excluded.status, updated_at = excluded.updated_at, body = excluded.body
                        """, [task.id.uuidString, task.projectID.uuidString, task.title, task.status.rawValue,
                              task.createdAt.timeIntervalSince1970, task.updatedAt.timeIntervalSince1970, body])
                }
                try sync("schedules", schedules.map { ($0.id.uuidString, $0) }) { schedule, body in
                    try database.run("""
                        INSERT INTO schedules (id, project_id, name, body) VALUES (?, ?, ?, ?)
                        ON CONFLICT(id) DO UPDATE SET project_id = excluded.project_id, name = excluded.name,
                            body = excluded.body
                        """, [schedule.id.uuidString, schedule.projectID.uuidString, schedule.name, body])
                }
                try sync("settings", [("app", settings)]) { _, body in
                    try database.run("""
                        INSERT INTO settings (id, body) VALUES ('app', ?)
                        ON CONFLICT(id) DO UPDATE SET body = excluded.body
                        """, [body])
                }
            }
            dirty = false
        } catch {
            // The transaction rolled back, so forget what we thought was written and retry next tick.
            for table in savedRows.keys { savedRows[table] = nil }
            if !saveFailureReported {
                saveFailureReported = true
                alert = "Optimus could not save its data: \(error.localizedDescription)"
            }
        }
    }

    private var saveFailureReported = false

    /// Writes only the rows that changed since the last save, and deletes rows that are gone.
    private func sync<T: Encodable>(_ table: String, _ items: [(String, T)],
                                    write: (T, String) throws -> Void) throws {
        guard let database else { return }
        var known: [String: String]
        if let cached = savedRows[table] {
            known = cached
        } else {
            known = [:]
            for row in try database.records(in: table) where (try? JSONSerialization.jsonObject(with: row.body)) != nil {
                known[row.id] = String(decoding: row.body, as: UTF8.self)
            }
        }
        var live = Set<String>()
        for (id, item) in items {
            live.insert(id)
            let body = String(decoding: try Self.encoder.encode(item), as: UTF8.self)
            if known[id] != body {
                try write(item, body)
                known[id] = body
            }
        }
        for id in known.keys where !live.contains(id) {
            try database.run("DELETE FROM \(table) WHERE id = ?", [id])
            known[id] = nil
        }
        savedRows[table] = known
    }

    private func ensureGlobalProject() {
        guard !projects.contains(where: \.isGlobal) else { return }
        projects.append(Project(name: "Global", path: Library.userBase.path, isGlobal: true))
    }

    /// Tasks that were running when Optimus last quit keep going as detached processes.
    /// Pick their logs back up from the start; `pump` decides whether they are still alive.
    private func recoverRunningTasks() {
        for i in tasks.indices where tasks[i].status == .running {
            let task = tasks[i]
            guard !task.runs.isEmpty else {
                tasks[i].status = .interrupted
                tasks[i].pid = nil
                continue
            }
            var events: [TranscriptEvent] = []
            for run in task.runs.dropLast() { Self.appendRun(run, into: &events) }
            let last = task.runs[task.runs.count - 1]
            tasks[i].runs[task.runs.count - 1].turns = 0
            tasks[i].runs[task.runs.count - 1].costUSD = 0
            tasks[i].runs[task.runs.count - 1].sessionCost = nil
            if last.clearedOffset == nil { events += Self.promptEvents(last.prompt, auto: last.auto, images: last.images) }
            transcripts[task.id] = events
            tails[task.id] = TailState(runIndex: task.runs.count - 1, offset: last.logStart ?? 0)
        }
    }

    // MARK: - Queries

    func project(_ id: UUID) -> Project? { projects.first { $0.id == id } }
    func task(_ id: UUID) -> AgentTask? { tasks.first { $0.id == id } }
    private func index(_ id: UUID) -> Int? { tasks.firstIndex { $0.id == id } }

    func tasks(for projectID: UUID) -> [AgentTask] {
        tasks.filter { $0.projectID == projectID }.sorted { $0.createdAt > $1.createdAt }
    }

    var runningCount: Int { tasks.filter { $0.status == .running }.count }
    var queuedCount: Int { tasks.filter { $0.status == .queued }.count }
    var attentionCount: Int {
        tasks.filter { $0.unread && [.failed, .blocked, .interrupted].contains($0.status) }.count
    }

    /// Finished tasks for the status lists: newest first, unless the user has dragged them around.
    /// Anything that finishes after a manual arrangement goes back on top.
    var recentTasks: [AgentTask] {
        let finished = tasks.filter { !$0.status.isActive }
            .sorted { ($0.finishedAt ?? $0.updatedAt) > ($1.finishedAt ?? $1.updatedAt) }
        guard let manual = settings.recentOrder, !manual.isEmpty else { return finished }
        var position: [UUID: Int] = [:]
        for (index, id) in manual.enumerated() { position[id] = index }
        let fresh = finished.filter { position[$0.id] == nil }
        let placed = finished.filter { position[$0.id] != nil }.sorted { position[$0.id]! < position[$1.id]! }
        return fresh + placed
    }

    /// Drops one finished task onto another: it takes that card's place and the rest shift.
    func moveRecent(_ id: UUID, onto target: UUID) {
        var order = recentTasks.map(\.id)
        guard id != target, let from = order.firstIndex(of: id), let to = order.firstIndex(of: target) else { return }
        order.remove(at: from)
        order.insert(id, at: to)
        settings.recentOrder = order
    }

    /// Saves a new arrangement of the visible finished cards; any beyond them keep their order below.
    func setRecentOrder(visible: [UUID]) {
        let rest = recentTasks.map(\.id).filter { !visible.contains($0) }
        settings.recentOrder = visible + rest
    }

    func resetRecentOrder() { settings.recentOrder = nil }

    var sortedProjects: [Project] {
        projects.sorted { a, b in
            if a.isGlobal != b.isGlobal { return !a.isGlobal }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    func libraryBase(for scope: LibraryScope) -> URL? {
        switch scope {
        case .user: return Library.userBase
        case .project(let id): return project(id).map { $0.url.appendingPathComponent(".claude") }
        }
    }

    // MARK: - Projects

    @discardableResult
    func addProject(at url: URL) -> UUID {
        let path = url.standardizedFileURL.path
        if let existing = projects.first(where: { $0.path == path }) { return existing.id }
        var project = Project(name: url.lastPathComponent, path: path)
        project.defaultPermissionMode = Preferences.permissionMode
        project.defaultModel = Preferences.model
        project.defaultEffort = Preferences.effort.isEmpty ? nil : Preferences.effort
        projects.append(project)
        return project.id
    }

    /// Removes the project from Optimus only; nothing on disk in the project is touched.
    func removeProject(_ id: UUID) {
        guard let project = project(id), !project.isGlobal else { return }
        for task in tasks where task.projectID == id { deleteTask(task.id) }
        schedules.removeAll { $0.projectID == id }
        promptDrafts[id] = nil
        projects.removeAll { $0.id == id }
        if selection == .project(id) { selection = .activity }
    }

    // MARK: - Tasks

    @discardableResult
    func createTask(projectID: UUID, prompt: String, continuous: Bool, maxIterations: Int = 10,
                    permissionMode: PermissionMode, model: String, effort: String? = nil, title: String? = nil,
                    scheduleID: UUID? = nil, budgetUSD: Double? = nil, images: [String] = []) -> UUID {
        let firstLine = prompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? prompt
        var task = AgentTask(projectID: projectID,
                             title: title ?? String(firstLine.prefix(70)))
        task.continuous = continuous
        task.maxIterations = max(1, maxIterations)
        task.permissionMode = permissionMode
        task.model = model
        task.effort = effort?.isEmpty == false ? effort : nil
        task.scheduleID = scheduleID
        task.budgetUSD = budgetUSD
        task.pendingPrompts = [PendingPrompt(text: prompt, images: images.isEmpty ? nil : images)]
        tasks.append(task)
        transcripts[task.id] = []
        startQueued()
        return task.id
    }

    /// Queues another message for the task's session. It is sent as soon as the current run ends.
    func send(_ text: String, to id: UUID, images: [String] = []) {
        guard let i = index(id) else { return }
        ensureTranscript(id)
        tasks[i].pendingPrompts.append(PendingPrompt(text: text, images: images.isEmpty ? nil : images))
        tasks[i].updatedAt = Date()
        if tasks[i].status != .running {
            tasks[i].status = .queued
            tasks[i].finishedAt = nil
            tasks[i].iteration = 0
            tasks[i].retries = nil
            tasks[i].retryAt = nil
            startQueued()
        }
    }

    func stop(_ id: UUID) {
        guard let i = index(id) else { return }
        switch tasks[i].status {
        case .running:
            tails[id]?.stopRequested = true
            tails[id]?.stopRequestedAt = Date()
            tasks[i].activity = "Stopping…"
            if let process = live[id] {
                // Ask the open process to drop what it is doing. It stays ready for the next
                // message, and the session records that the request was interrupted.
                tails[id]?.interrupted = true
                let input = process.input
                let request = Data(#"{"type":"control_request","request_id":"stop-\#(UUID().uuidString)","request":{"subtype":"interrupt"}}"#.utf8 + [0x0A])
                inputQueue.async { try? input.write(contentsOf: request) }
            } else if let pid = tasks[i].pid {
                Self.signal(pid, SIGTERM)
            }
        case .queued:
            tasks[i].pendingPrompts.removeAll()
            tasks[i].retryAt = nil
            tasks[i].status = .stopped
            tasks[i].finishedAt = Date()
        default:
            break
        }
    }

    /// Empties the task's history. Logs and costs are kept; only what the task shows and
    /// remembers goes. A running task carries on, unless `stopping`, which ends it first.
    func clearHistory(_ id: UUID, stopping: Bool = false) {
        guard let i = index(id) else { return }
        if stopping {
            tasks[i].pendingPrompts.removeAll()
            if tasks[i].status == .running {
                clearWhenStopped.insert(id)
                stop(id)
            } else if tasks[i].status == .queued {
                stop(id)
            }
        }
        let running = tasks[i].status == .running
        for n in tasks[i].runs.indices { tasks[i].runs[n].cleared = true }
        if running, let tail = tails[id], tail.runIndex < tasks[i].runs.count {
            // The pass in progress stays, minus everything it has shown so far.
            tasks[i].runs[tail.runIndex].cleared = nil
            tasks[i].runs[tail.runIndex].clearedOffset = tail.offset - UInt64(tail.buffer.count)
        } else {
            // Nothing is running, so the next message starts a new session with no memory of this one.
            tasks[i].sessionID = nil
            tasks[i].activity = ""
            tasks[i].contextTokens = nil
            releaseProcess(id)
        }
        tasks[i].summary = nil
        tasks[i].lastMessage = ""
        tasks[i].unread = false
        transcripts[id] = [TranscriptEvent(kind: .note(running && !stopping
            ? "History cleared. The current pass is still running."
            : "History cleared."))]
    }

    func deleteTask(_ id: UUID) {
        guard let i = index(id) else { return }
        if tasks[i].status == .running, let pid = tasks[i].pid {
            Self.signal(pid, SIGTERM)
            if tails[id]?.ownChild == true { orphans.append(pid) }
        }
        releaseProcess(id)
        tails[id] = nil
        transcripts[id] = nil
        try? FileManager.default.removeItem(at: logsDir.appendingPathComponent(id.uuidString))
        ImageAttachment.remove(tasks[i].runs.flatMap { $0.images ?? [] } + tasks[i].pendingPrompts.flatMap { $0.images ?? [] })
        tasks.remove(at: i)
        if settings.recentOrder?.contains(id) == true { settings.recentOrder?.removeAll { $0 == id } }
        if selectedTaskID == id { selectedTaskID = nil }
    }

    /// Signals a task's process and whatever it started. Each task leads its own process group;
    /// one started by an older build does not, and the group signal simply finds nothing.
    private static func signal(_ pid: pid_t, _ sig: Int32) {
        guard pid > 1 else { return }
        if kill(-pid, sig) != 0 { kill(pid, sig) }
    }

    func reveal(_ id: UUID) {
        guard let task = task(id) else { return }
        selection = .project(task.projectID)
        selectedTaskID = id
    }

    func markRead(_ id: UUID) {
        guard let i = index(id), tasks[i].unread else { return }
        tasks[i].unread = false
    }

    /// Opens the task's session in an interactive Claude Code terminal.
    func openInTerminal(_ id: UUID) {
        guard let task = task(id), let sid = task.sessionID,
              let project = project(task.projectID) else { return }
        guard let claude = resolveClaudePath() else {
            alert = "Could not find the claude command. Set its path in Settings."
            return
        }
        let dir = supportDir.appendingPathComponent("handoff")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("\(id.uuidString).command")
        let body = "#!/bin/zsh\ncd \(shellQuote(project.path)) && exec \(shellQuote(claude)) --resume \(shellQuote(sid))\n"
        do {
            try body.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            NSWorkspace.shared.open(script)
        } catch {
            alert = "Could not open Terminal: \(error.localizedDescription)"
        }
    }

    // MARK: - Memory between tasks

    static let retryDelays: [TimeInterval] = [5 * 60, 15 * 60, 30 * 60]
    static let retryPrompt = "The previous pass was cut off before it finished. Check the current state, then continue where you left off."

    /// Finished tasks in a project that have something to pass on, newest first.
    func history(for projectID: UUID, excluding taskID: UUID? = nil) -> [AgentTask] {
        tasks.filter { task in
            task.projectID == projectID && task.id != taskID && !task.status.isActive
                && !(task.summary ?? task.lastMessage).isEmpty
        }
        .sorted { ($0.finishedAt ?? $0.updatedAt) > ($1.finishedAt ?? $1.updatedAt) }
    }

    private func historyContext(for task: AgentTask, in project: Project) -> String? {
        guard project.shareHistory ?? true else { return nil }
        let past = history(for: project.id, excluding: task.id).prefix(8)
        guard !past.isEmpty else { return nil }
        let entries = past.map { old -> String in
            let when = (old.finishedAt ?? old.updatedAt).formatted(date: .abbreviated, time: .shortened)
            let text = (old.summary ?? old.lastMessage)
                .split(whereSeparator: \.isNewline).joined(separator: " ")
            return "- \(when) — \"\(old.title)\" (\(old.status.label.lowercased())): \(text.prefix(600))"
        }
        return """
        Optimus keeps a log of earlier background tasks in this project, newest first. Use it to \
        understand what has already been done or decided, so you don't repeat or contradict it. It \
        may be out of date: check the code or the source system before relying on a detail.

        \(entries.joined(separator: "\n"))
        """
    }

    /// Sent on Optimus's own initiative to shrink a long history into a summary.
    static let compactPrompt = "/compact"

    /// Messages Optimus sends on the user's behalf; not worth recalling with the up arrow.
    static let cannedPrompts: Set<String> = [
        "Continue where you left off.",
        "I've now allowed the tools that were blocked. Please try again and carry on.",
        "Permissions have been relaxed. Please retry what was blocked and carry on.",
    ]

    /// What the user has typed before, newest first: this task's own messages, then the rest of
    /// the project's. Used to recall a past prompt with the up arrow.
    func promptHistory(for taskID: UUID?, in projectID: UUID) -> [String] {
        func typed(_ task: AgentTask) -> [(Date, String)] {
            task.runs.filter { !$0.auto }.map { ($0.startedAt, $0.prompt) }
                + task.pendingPrompts.filter { !$0.auto }.map { (Date.distantFuture, $0.text) }
        }
        let own = tasks.filter { $0.id == taskID }.flatMap(typed).sorted { $0.0 > $1.0 }
        let others = tasks.filter { $0.projectID == projectID && $0.id != taskID }.flatMap(typed).sorted { $0.0 > $1.0 }
        var seen = Set<String>()
        return (own + others).map(\.1).filter { !Self.cannedPrompts.contains($0) && seen.insert($0).inserted }
    }

    func setShareHistory(_ on: Bool, for projectID: UUID) {
        guard let i = projects.firstIndex(where: { $0.id == projectID }) else { return }
        projects[i].shareHistory = on
    }

    // MARK: - Tool permissions

    /// Tools the task's latest pass tried to use and was refused, that the project still doesn't allow.
    func blockedTools(for id: UUID) -> [String] {
        guard let task = task(id), let events = transcripts[id] else { return [] }
        let allowed = project(task.projectID)?.allowedTools ?? []
        var blocked: [String] = []
        for event in events.reversed() {
            if case .userPrompt = event.kind { break }
            if case .tool(let call) = event.kind, let tool = call.deniedTool,
               !ToolRule.isCovered(tool, by: allowed), !blocked.contains(tool) {
                blocked.insert(tool, at: 0)
            }
        }
        return blocked
    }

    /// How many other calls (mostly shell commands) the latest pass had refused by a permission check.
    func refusedCommandCount(for id: UUID) -> Int {
        guard let events = transcripts[id] else { return 0 }
        var count = 0
        for event in events.reversed() {
            if case .userPrompt = event.kind { break }
            if case .tool(let call) = event.kind, call.isPermissionRefusal, call.deniedTool == nil { count += 1 }
        }
        return count
    }

    /// Changes the mode a task uses from its next pass on, optionally asking Claude to retry now.
    func setPermissionMode(_ mode: PermissionMode, for id: UUID, retry: Bool = false) {
        guard let i = index(id) else { return }
        tasks[i].permissionMode = mode
        rememberChoices(mode: mode, in: tasks[i].projectID)
        if retry {
            send("Permissions have been relaxed. Please retry what was blocked and carry on.", to: id)
        }
    }

    /// Takes effect from the task's next pass or message.
    func setEffort(_ effort: String, for id: UUID) {
        guard let i = index(id) else { return }
        tasks[i].effort = effort.isEmpty ? nil : effort
        rememberChoices(effort: effort, in: tasks[i].projectID)
    }

    /// Keeps a choice as the starting point for later tasks: everywhere through user defaults,
    /// and on the project, which its schedules follow.
    func rememberChoices(mode: PermissionMode? = nil, model: String? = nil, effort: String? = nil, in projectID: UUID) {
        let p = projects.firstIndex { $0.id == projectID }
        if let mode {
            Preferences.permissionMode = mode
            if let p, projects[p].defaultPermissionMode != mode { projects[p].defaultPermissionMode = mode }
        }
        if let model {
            Preferences.model = model
            if let p, projects[p].defaultModel != model { projects[p].defaultModel = model }
        }
        if let effort {
            Preferences.effort = effort
            let value = effort.isEmpty ? nil : effort
            if let p, projects[p].defaultEffort != value { projects[p].defaultEffort = value }
        }
    }

    /// Adds permission rules to the task's project and asks Claude to try again.
    func allow(_ rules: [String], andRetry id: UUID) {
        guard let task = task(id), let i = projects.firstIndex(where: { $0.id == task.projectID }) else { return }
        var allowed = projects[i].allowedTools ?? []
        for rule in rules where !allowed.contains(rule) {
            if let server = ToolRule.server(of: rule + "__"), rule == "mcp__\(server)" {
                allowed.removeAll { $0.hasPrefix("mcp__\(server)__") }
            }
            allowed.append(rule)
        }
        projects[i].allowedTools = allowed
        send("I've now allowed the tools that were blocked. Please try again and carry on.", to: id)
    }

    /// Allows or withdraws every tool of one MCP server for a project.
    func setServer(_ server: String, allowed: Bool, in projectID: UUID) {
        guard let i = projects.firstIndex(where: { $0.id == projectID }) else { return }
        var rules = projects[i].allowedTools ?? []
        // Either way the server's individual tool rules become redundant.
        rules.removeAll { $0 == "mcp__\(server)" || $0.hasPrefix("mcp__\(server)__") }
        if allowed { rules.append("mcp__\(server)") }
        projects[i].allowedTools = rules
    }

    func removeAllowedTool(_ rule: String, from projectID: UUID) {
        guard let i = projects.firstIndex(where: { $0.id == projectID }) else { return }
        projects[i].allowedTools?.removeAll { $0 == rule }
    }

    // MARK: - Transcripts

    private static func promptEvents(_ text: String, auto: Bool, images: [String]?) -> [TranscriptEvent] {
        var events = [TranscriptEvent(kind: .userPrompt(text, auto: auto))]
        if let images, !images.isEmpty { events.append(TranscriptEvent(kind: .attachments(images))) }
        return events
    }

    func ensureTranscript(_ id: UUID) {
        guard transcripts[id] == nil, let task = task(id) else { return }
        var events: [TranscriptEvent] = []
        for run in task.runs { Self.appendRun(run, into: &events) }
        transcripts[id] = events
    }

    private static func appendRun(_ run: RunRecord, into events: inout [TranscriptEvent]) {
        if run.cleared == true { return }
        if run.clearedOffset == nil { events += promptEvents(run.prompt, auto: run.auto, images: run.images) }
        if var data = try? Data(contentsOf: URL(fileURLWithPath: run.logPath)) {
            let size = UInt64(data.count)
            let start = min(max(run.logStart ?? 0, run.clearedOffset ?? 0), size)
            let end = max(start, min(run.logEnd ?? size, size))
            data = data.subdata(in: Int(start)..<Int(end))
            for line in data.split(separator: 0x0A) {
                StreamParser.ingest(StreamParser.parse(Data(line)), into: &events)
            }
        }
        if run.stopped == true, let last = events.last, case .result(let info) = last.kind, info.isError { events.removeLast() }
        if run.auto, run.prompt == compactPrompt, let last = events.last, case .result = last.kind { events.removeLast() }
        if let note = run.errorNote {
            events.append(TranscriptEvent(kind: .error(note)))
        }
    }

    // MARK: - Engine

    private func readRunning() {
        guard !tails.isEmpty else { return }
        for id in tasks.filter({ $0.status == .running }).map(\.id) { pump(id) }
        startQueued()
    }

    private func tick() {
        tickCount += 1
        for id in tasks.filter({ $0.status == .running }).map(\.id) { pump(id) }
        startQueued()
        if tickCount % 10 == 0 { checkSchedules() }
        if tickCount % 600 == 0, tasks.contains(where: { $0.status == .running }) { refreshCredits() }
        if tickCount % 4 == 0 {
            if dirty { saveNow() }
            updateActivity()
            checkIdleProcesses()
            if !orphans.isEmpty {
                var status: Int32 = 0
                orphans.removeAll { waitpid($0, &status, WNOHANG) != 0 }
            }
        }
    }

    /// While there is work to do, stop macOS from napping the app (which would slow the timer that
    /// starts passes and schedules) and, if asked, from sleeping the Mac under a running task.
    private func updateActivity() {
        let busy = tasks.contains { $0.status.isActive } || schedules.contains(where: \.enabled)
        let keepAwake = (settings.keepAwake ?? false) && tasks.contains { $0.status == .running }
        if let token = activityToken, !busy || keepAwake != activityKeepsAwake {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
        if busy, activityToken == nil {
            activityKeepsAwake = keepAwake
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: keepAwake ? [.userInitiated] : [.userInitiatedAllowingIdleSystemSleep],
                reason: "Running background Claude Code tasks")
        }
    }

    private func startQueued() {
        var running = runningCount
        let now = Date()
        let waiting = tasks.filter { $0.status == .queued && ($0.retryAt ?? .distantPast) <= now }
            .sorted { $0.updatedAt < $1.updatedAt }
        for task in waiting {
            guard running < max(1, settings.maxConcurrent) else { break }
            if startRun(task.id) { running += 1 }
        }
    }

    /// The arguments a task's process is started with, and a signature of the ones that stay
    /// fixed for its life, which decides whether an open process can take the next message.
    private func launchPlan(for task: AgentTask, in project: Project, claude: String) -> (args: [String], signature: String) {
        var args = ["-p", "--output-format", "stream-json", "--verbose",
                    // Structured input, so the process can take further messages after this one.
                    "--input-format", "stream-json",
                    "--permission-mode", task.permissionMode.rawValue]
        if !task.model.isEmpty { args += ["--model", task.model] }
        if let effort = task.effort, !effort.isEmpty { args += ["--effort", effort] }
        // Everything that is fixed for the life of a process, and so decides whether one can be reused.
        var fixed = [claude, project.path] + args
        if let sid = task.sessionID { args += ["--resume", sid] }
        var extraPrompt: [String] = []
        if task.continuous { extraPrompt.append(Self.continuousSystemPrompt) }
        // A brand-new session is told what earlier tasks here did; later passes already know.
        if task.sessionID == nil, let history = historyContext(for: task, in: project) { extraPrompt.append(history) }
        if !extraPrompt.isEmpty { args += ["--append-system-prompt", extraPrompt.joined(separator: "\n\n")] }
        if let allowed = project.allowedTools, !allowed.isEmpty { args += ["--allowedTools"] + allowed }
        fixed += [task.continuous ? "continuous" : "single"] + (project.allowedTools ?? [])
        let signature = fixed.joined(separator: "\u{1F}")
        return (args, signature)
    }

    /// Starts a task's process with nothing to do yet and keeps it open for its messages.
    @discardableResult
    private func openProcess(for id: UUID, run n: Int, args: [String], signature: String,
                             claude: String, directory: String) throws -> LiveProcess {
        let dir = logsDir.appendingPathComponent(id.uuidString)
        let log = dir.appendingPathComponent("run-\(n).jsonl")
        let err = dir.appendingPathComponent("run-\(n).err")
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        fm.createFile(atPath: log.path, contents: nil)
        fm.createFile(atPath: err.path, contents: nil)
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { throw POSIXError(.EMFILE) }
        let pid: pid_t
        do {
            // Output goes to files and the process gets a session of its own, so it survives
            // Optimus quitting. Its input is a pipe: when Optimus goes, the pipe closes, and
            // the process finishes the pass it is on and exits.
            pid = try Self.spawnDetached(executable: claude, arguments: args,
                                         environment: Self.childEnvironment(), directory: directory,
                                         stdin: ends[0], stdout: log.path, stderr: err.path)
        } catch {
            close(ends[0]); close(ends[1])
            throw error
        }
        close(ends[0])
        _ = fcntl(ends[1], F_SETFD, FD_CLOEXEC)
        // A write to a process that has died should fail quietly, not end Optimus.
        _ = fcntl(ends[1], F_SETNOSIGPIPE, 1)
        let process = LiveProcess(pid: pid, input: FileHandle(fileDescriptor: ends[1], closeOnDealloc: true),
                                  signature: signature, logPath: log.path)
        live[id] = process
        return process
    }

    /// Starts a task's process ahead of its next message, so the few seconds Claude Code takes
    /// to start are spent while the message is still being typed. It costs no tokens.
    func prewarm(_ id: UUID) {
        guard let task = task(id), !task.status.isActive, task.sessionID != nil, live[id] == nil,
              let claude = resolveClaudePath(), let project = project(task.projectID),
              FileManager.default.fileExists(atPath: project.path) else { return }
        let plan = launchPlan(for: task, in: project, claude: claude)
        if var process = try? openProcess(for: id, run: task.runs.count, args: plan.args, signature: plan.signature,
                                          claude: claude, directory: project.path) {
            process.idleSince = Date()
            process.unused = true
            live[id] = process
        }
    }

    @discardableResult
    private func startRun(_ id: UUID) -> Bool {
        guard let i = index(id) else { return false }
        guard !tasks[i].pendingPrompts.isEmpty else {
            tasks[i].status = .completed
            return false
        }
        ensureTranscript(id)
        let pending = tasks[i].pendingPrompts.removeFirst()
        let task = tasks[i]

        func fail(_ message: String) -> Bool {
            tasks[i].status = .failed
            tasks[i].finishedAt = Date()
            tasks[i].activity = ""
            tasks[i].lastMessage = message
            tasks[i].unread = !(selectedTaskID == id && selection == .project(task.projectID))
            transcripts[id, default: []] += Self.promptEvents(pending.text, auto: pending.auto, images: pending.images)
            transcripts[id, default: []].append(TranscriptEvent(kind: .error(message)))
            return false
        }

        guard let claude = resolveClaudePath() else {
            return fail("Could not find the claude command. Install Claude Code or set its path in Settings.")
        }
        guard let project = project(task.projectID) else { return fail("The project for this task no longer exists.") }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: project.path, isDirectory: &isDir), isDir.boolValue else {
            return fail("The project folder \(project.displayPath) is missing.")
        }

        let n = task.runs.count
        let (args, signature) = launchPlan(for: task, in: project, claude: claude)

        var outgoing = pending.text
        let compacting = pending.auto && pending.text == Self.compactPrompt
        if task.cutOff == true, !compacting {
            outgoing = "[The previous request was stopped before it finished. Do not continue it unless this message asks you to.]\n\n" + outgoing
            tasks[i].cutOff = nil
        }
        guard let line = ImageAttachment.inputLine(text: outgoing, images: pending.images ?? []) else {
            return fail("Could not prepare the message to send.")
        }
        let message = Data(line.utf8)

        let now = Date()
        var record: RunRecord
        var startOffset: UInt64 = 0
        let pid: pid_t
        var status: Int32 = 0
        if let process = live[id], process.signature == signature, task.sessionID != nil,
           waitpid(process.pid, &status, WNOHANG) == 0 {
            // The process from the last pass is still open: hand it the message directly.
            pid = process.pid
            // Start after anything it wrote on its own since the last pass ended.
            let size = (try? FileManager.default.attributesOfItem(atPath: process.logPath)[.size] as? NSNumber)?.uint64Value
            record = RunRecord(prompt: pending.text, auto: pending.auto, logPath: process.logPath, startedAt: now)
            // One started ahead of time has the whole log to itself.
            if !process.unused {
                startOffset = max(process.nextOffset, size ?? 0)
                record.logStart = startOffset
                if let previous = tasks[i].runs.lastIndex(where: { $0.logPath == process.logPath }) {
                    tasks[i].runs[previous].logEnd = startOffset
                }
            }
            live[id]?.idleSince = nil
            live[id]?.unused = false
            let input = process.input
            inputQueue.async { try? input.write(contentsOf: message) }
        } else {
            releaseProcess(id)
            let process: LiveProcess
            do {
                process = try openProcess(for: id, run: n, args: args, signature: signature,
                                          claude: claude, directory: project.path)
            } catch {
                return fail("Could not start Claude Code: \(error.localizedDescription)")
            }
            pid = process.pid
            let input = process.input
            inputQueue.async { try? input.write(contentsOf: message) }
            record = RunRecord(prompt: pending.text, auto: pending.auto, logPath: process.logPath, startedAt: now)
        }

        if task.sessionID == nil { record.newSession = true }
        record.images = pending.images
        tasks[i].runs.append(record)
        tasks[i].pid = pid
        tasks[i].retryAt = nil
        tasks[i].status = .running
        tasks[i].startedAt = now
        tasks[i].finishedAt = nil
        tasks[i].updatedAt = now
        tasks[i].activity = compacting ? "Compacting history…" : startOffset > 0 ? "Working…" : "Starting…"
        transcripts[id, default: []] += Self.promptEvents(pending.text, auto: pending.auto, images: pending.images)
        tails[id] = TailState(runIndex: n, offset: startOffset, ownChild: true)
        return true
    }

    /// Lets go of a task's open process, if it has one. With its input closed it finishes
    /// whatever it is doing and exits.
    private func releaseProcess(_ id: UUID) {
        guard let process = live.removeValue(forKey: id) else { return }
        let input = process.input
        inputQueue.async { try? input.close() }
        orphans.append(process.pid)
    }

    /// Lets go of processes that have sat idle too long, and forgets ones that have exited.
    private func checkIdleProcesses() {
        let now = Date()
        for (id, process) in live {
            guard let since = process.idleSince else { continue }
            var status: Int32 = 0
            if now.timeIntervalSince(since) > Self.idleLimit || waitpid(process.pid, &status, WNOHANG) != 0 {
                releaseProcess(id)
            }
        }
    }

    /// Reads whatever the run has written since the last tick and notices when it has exited.
    private func pump(_ id: UUID) {
        guard let tail = tails[id], let i = index(id), tail.runIndex < tasks[i].runs.count else {
            if let i = index(id) { tasks[i].status = .interrupted; tasks[i].pid = nil }
            tails[id] = nil
            return
        }
        let fresh = drain(id)
        // A process that stays open doesn't exit when a pass ends; its result line is the signal.
        if live[id] != nil, tails[id]?.result != nil {
            finalize(id)
            return
        }
        if fresh { return }

        let pid = tasks[i].pid
        if isAlive(tail: tail, pid: pid) {
            // Asked to stop but still going after a grace period: stop asking nicely.
            if let asked = tail.stopRequestedAt, let pid {
                let waited = Date().timeIntervalSince(asked)
                if tail.interrupted, waited > 3 {
                    // The interrupt went unanswered: end the process instead.
                    tails[id]?.interrupted = false
                    tails[id]?.stopRequestedAt = Date()
                    Self.signal(pid, SIGTERM)
                } else if !tail.interrupted, waited > 6 {
                    Self.signal(pid, SIGKILL)
                    tails[id]?.stopRequestedAt = nil
                }
            }
            return
        }
        // The process is gone. Its last lines (usually the result) may have landed between the
        // read above and that check, so read once more, including a final line with no newline.
        drain(id, flush: true)
        finalize(id)
    }

    /// Feeds newly written log lines into the transcript. Returns true if there was anything new.
    @discardableResult
    private func drain(_ id: UUID, flush: Bool = false) -> Bool {
        guard var tail = tails[id], let i = index(id) else { return false }
        let logURL = URL(fileURLWithPath: tasks[i].runs[tail.runIndex].logPath)
        var chunk = Data()
        if let handle = try? FileHandle(forReadingFrom: logURL) {
            try? handle.seek(toOffset: tail.offset)
            chunk = (try? handle.readToEnd()) ?? Data()
            try? handle.close()
        }
        guard !chunk.isEmpty || (flush && !tail.buffer.isEmpty) else { return false }

        // Where the first buffered line starts in the log.
        var position = tail.offset - UInt64(tail.buffer.count)
        tail.offset += UInt64(chunk.count)
        tail.buffer.append(chunk)
        var events = transcripts[id] ?? []
        var task = tasks[i]
        // After a relaunch the log is read again from the top for its cost and turn counts;
        // lines from before a `/clear` are counted but not shown.
        let hiddenBefore = task.runs[tail.runIndex].clearedOffset ?? 0
        var discarded: [TranscriptEvent] = []
        var lines = tail.buffer.split(separator: 0x0A, omittingEmptySubsequences: false).map { Data($0) }
        // Whatever follows the last newline is an unfinished line; keep it for next time.
        tail.buffer = flush ? Data() : (lines.popLast() ?? Data())
        for line in lines {
            let start = position
            position += UInt64(line.count) + 1
            guard !line.isEmpty else { continue }
            let items = StreamParser.parse(line)
            if start < hiddenBefore {
                StreamParser.ingest(items, into: &discarded)
            } else {
                StreamParser.ingest(items, into: &events)
            }
            for item in items { apply(item, to: &task, tail: &tail) }
        }
        task.updatedAt = Date()
        transcripts[id] = events
        tasks[i] = task
        tails[id] = tail
        return !chunk.isEmpty
    }

    private func apply(_ item: StreamItem, to task: inout AgentTask, tail: inout TailState) {
        switch item {
        case .sessionInit(let sid, let servers):
            task.sessionID = sid
            if !servers.isEmpty, let p = projects.firstIndex(where: { $0.id == task.projectID }),
               projects[p].knownServers != servers {
                projects[p].knownServers = servers
            }
        case .text(let text):
            task.lastMessage = String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(240))
            task.activity = "Writing…"
        case .thinking:
            task.activity = "Thinking…"
        case .toolUse(let call):
            task.activity = call.summary.isEmpty ? call.name : "\(call.name): \(call.summary)"
        case .toolResult:
            break
        case .context(let tokens):
            task.contextTokens = tokens
        case .rateLimit(var info):
            // Only note a change: this arrives with every request, and the timestamp alone
            // shouldn't trigger a save each time.
            info.seenAt = settings.rateLimit?.seenAt ?? info.seenAt
            if settings.rateLimit != info {
                info.seenAt = Date()
                settings.rateLimit = info
            }
        case .result(let info):
            tail.result = info
            if let sid = info.sessionID { task.sessionID = sid }
            // One run can report several results (work resumed after a background command).
            // Cost is a running total for the whole session, across resumes, so the run is
            // charged only what it added. Turns are counted per result.
            let total = max(task.runs[tail.runIndex].sessionCost ?? 0, info.costUSD)
            task.runs[tail.runIndex].costUSD = task.costAdded(byRun: tail.runIndex, reporting: total)
            task.runs[tail.runIndex].sessionCost = total
            task.runs[tail.runIndex].turns += info.turns
        }
    }

    private func isAlive(tail: TailState, pid: Int32?) -> Bool {
        guard let pid, pid > 0 else { return false }
        if tail.ownChild {
            // Our own child stays a zombie until reaped, so ask waitpid rather than kill.
            var status: Int32 = 0
            return waitpid(pid, &status, WNOHANG) == 0
        }
        guard kill(pid, 0) == 0 else { return false }
        // Guard against the pid having been reused by something unrelated.
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        let path = String(cString: buffer).lowercased()
        return path.contains("claude") || path.contains("node")
    }

    private func finalize(_ id: UUID) {
        guard let tail = tails[id], let i = index(id) else { return }
        tails[id] = nil
        let now = Date()
        var task = tasks[i]
        var status: Int32 = 0
        let answered = tail.result.map { !$0.isError || tail.interrupted } ?? false
        if answered, !tail.stopRequested || tail.interrupted, let process = live[id],
           waitpid(process.pid, &status, WNOHANG) == 0 {
            // The process stays open for the next message; note where its output has got to.
            live[id]?.idleSince = now
            live[id]?.nextOffset = tail.offset - UInt64(tail.buffer.count)
        } else {
            releaseProcess(id)
            if tail.stopRequested { task.cutOff = true }
        }
        task.pid = nil
        task.activity = ""
        task.updatedAt = now
        task.runs[tail.runIndex].endedAt = now
        var events = transcripts[id] ?? []
        var notify: String?

        let run = task.runs[tail.runIndex]
        if run.auto, run.prompt == Self.compactPrompt, !tail.stopRequested {
            // A compaction is housekeeping: it never changes how the task turned out.
            if let result = tail.result, !result.isError { task.contextTokens = nil }
            if let last = events.last, case .result = last.kind { events.removeLast() }
            task.status = task.pendingPrompts.isEmpty ? (task.afterCompact ?? .completed) : .queued
            task.afterCompact = nil
            if task.status != .queued { task.finishedAt = now }
            tasks[i] = task
            transcripts[id] = events
            startQueued()
            return
        }

        if tail.stopRequested {
            // An interrupted pass reports itself as an error; that isn't news to whoever stopped it.
            if let last = events.last, case .result(let info) = last.kind, info.isError { events.removeLast() }
            task.runs[tail.runIndex].stopped = true
            task.status = .stopped
            task.pendingPrompts.removeAll { $0.auto }
        } else if let result = tail.result, !result.isError {
            task.retries = nil
            let summary = StreamParser.stripMarkers(result.text)
            if !summary.isEmpty { task.summary = String(summary.prefix(1500)) }
            if !task.pendingPrompts.isEmpty {
                // Something is already waiting to be sent, which may be exactly what unblocks it.
                task.status = .queued
            } else if result.text.contains(Self.blockedMarker) {
                task.status = .blocked
                notify = "Needs you"
            } else if task.continuous && !result.text.contains(Self.completeMarker) {
                if let budget = task.budgetUSD, task.costUSD >= budget {
                    task.status = .blocked
                    events.append(TranscriptEvent(kind: .note(
                        "Paused at the \(formatCost(budget)) spend limit (\(formatCost(task.costUSD)) so far). Send a message to keep going.")))
                    notify = "Paused at the spend limit"
                } else if task.iteration + 1 < task.maxIterations {
                    task.iteration += 1
                    task.pendingPrompts.append(PendingPrompt(text: Self.continuePrompt, auto: true))
                    task.status = .queued
                } else {
                    task.status = .blocked
                    events.append(TranscriptEvent(kind: .note(
                        "Paused after \(task.maxIterations) passes without a completion signal. Send a message to keep going.")))
                    notify = "Paused at the pass limit"
                }
            } else {
                task.status = .completed
                notify = "Finished"
            }
        } else {
            let stderr = Self.tail(of: task.runs[tail.runIndex].logPath.replacingOccurrences(of: ".jsonl", with: ".err"))
            var note: String
            if let result = tail.result {
                note = result.text.isEmpty ? "Claude Code reported an error." : result.text
                task.status = .failed
            } else if !tail.ownChild {
                note = "This run ended while Optimus was not watching, before it reported a result."
                task.status = .interrupted
            } else {
                note = "Claude Code exited before reporting a result."
                task.status = .failed
            }
            if !stderr.isEmpty { note += "\n\n" + stderr }
            task.runs[tail.runIndex].errorNote = note
            events.append(TranscriptEvent(kind: .error(note)))
            notify = task.status == .interrupted ? "Interrupted" : "Failed"

            // A long-running task shouldn't die on one bad pass (usage limit, network drop, crash):
            // wait, then pick the same session back up. Three strikes and it really has failed.
            let attempt = task.retries ?? 0
            if task.continuous, task.sessionID != nil, attempt < Self.retryDelays.count {
                let wait = Self.retryDelays[attempt]
                task.retries = attempt + 1
                task.retryAt = now.addingTimeInterval(wait)
                task.pendingPrompts.insert(PendingPrompt(text: Self.retryPrompt, auto: true), at: 0)
                task.status = .queued
                events.append(TranscriptEvent(kind: .note(
                    "Optimus will try again at \(task.retryAt!.formatted(date: .omitted, time: .shortened)) (attempt \(attempt + 1) of \(Self.retryDelays.count)).")))
                notify = nil
            }
        }

        if task.status != .queued {
            task.finishedAt = now
            task.unread = !(selectedTaskID == id && selection == .project(task.projectID))
            if settings.recentOrder?.contains(id) == true { settings.recentOrder?.removeAll { $0 == id } }
        }
        // A long history is re-read on every step. Shrink it now, while it is still cached
        // and cheap to read, rather than when the task is next picked up.
        let limit = settings.compactLimit
        if limit > 0, (task.contextTokens ?? 0) > limit, !tail.stopRequested,
           let result = tail.result, !result.isError, [.completed, .blocked, .queued].contains(task.status) {
            task.afterCompact = task.status == .queued ? nil : task.status
            task.pendingPrompts.insert(PendingPrompt(text: Self.compactPrompt, auto: true), at: 0)
            task.status = .queued
        }
        tasks[i] = task
        transcripts[id] = events
        if clearWhenStopped.remove(id) != nil { clearHistory(id) }
        if let notify { self.notify(title: "\(notify): \(task.title)", body: plainSnippet(task.lastMessage), taskID: id) }
        if task.status != .queued { refreshCredits() }
        startQueued()
    }

    // MARK: - Schedules

    private func checkSchedules() {
        let now = Date()
        for i in schedules.indices where schedules[i].enabled && schedules[i].nextRun <= now {
            let schedule = schedules[i]
            schedules[i].nextRun = now.addingTimeInterval(Double(max(1, schedule.intervalMinutes)) * 60)
            // Never stack a new run on top of one that is still going.
            if tasks.contains(where: { $0.scheduleID == schedule.id && $0.status.isActive }) { continue }
            launch(schedule: schedule)
            schedules[i].lastRun = now
        }
    }

    func runNow(_ scheduleID: UUID) {
        guard let i = schedules.firstIndex(where: { $0.id == scheduleID }) else { return }
        let id = launch(schedule: schedules[i])
        schedules[i].lastRun = Date()
        if let id { reveal(id) }
    }

    @discardableResult
    private func launch(schedule: Schedule) -> UUID? {
        guard let project = project(schedule.projectID) else { return nil }
        let stamp = Date().formatted(date: .abbreviated, time: .shortened)
        return createTask(projectID: project.id, prompt: schedule.prompt, continuous: schedule.continuous,
                          permissionMode: project.defaultPermissionMode, model: project.defaultModel,
                          effort: project.defaultEffort,
                          title: "\(schedule.name) · \(stamp)", scheduleID: schedule.id)
    }

    // MARK: - Claude Code

    static let continuousSystemPrompt = """
    You are running unattended inside Optimus in continuous mode. Nobody is available to answer \
    questions, so work autonomously, make reasonable decisions, and note your assumptions. After each \
    turn you will be asked to continue until the whole task is done. Only when the entire task is \
    complete and verified, end your final message with a line containing exactly \(completeMarker). \
    If you are blocked on something only a person can resolve, explain what you need and end with a \
    line containing exactly \(blockedMarker).
    """

    static let continuePrompt = """
    Continue working on the task from where you left off. If everything is complete and verified, \
    reply with a brief summary ending in \(completeMarker).
    """

    func resolveClaudePath() -> String? {
        if let cachedClaudePath { return cachedClaudePath }
        if let missing = claudeMissingSince, Date().timeIntervalSince(missing) < 30 { return nil }
        let found = findClaude()
        cachedClaudePath = found
        claudeMissingSince = found == nil ? Date() : nil
        return found
    }

    private func findClaude() -> String? {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let custom = (settings.claudePath as NSString).expandingTildeInPath
        let candidates = [custom, "\(home)/.local/bin/claude", "\(home)/.claude/local/claude",
                          "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        if let found = candidates.first(where: { !$0.isEmpty && fm.isExecutableFile(atPath: $0) }) {
            return found
        }
        // Last resort: ask a login shell, which sees the user's real PATH.
        let probe = Process()
        let pipe = Pipe()
        probe.executableURL = URL(fileURLWithPath: "/bin/zsh")
        probe.arguments = ["-lc", "command -v claude"]
        probe.standardOutput = pipe
        probe.standardError = FileHandle.nullDevice
        guard (try? probe.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        probe.waitUntilExit()
        let path = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return fm.isExecutableFile(atPath: path) ? path : nil
    }

    /// Starts a process in a new session, detached from Optimus. macOS ends an app's remaining
    /// process group when the app quits; a task in its own session is left alone.
    private static func spawnDetached(executable: String, arguments: [String], environment: [String: String],
                                      directory: String, stdin: Int32, stdout: String,
                                      stderr: String) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, stdin, 0)
        posix_spawn_file_actions_addopen(&actions, 1, stdout, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        posix_spawn_file_actions_addopen(&actions, 2, stderr, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        posix_spawn_file_actions_addchdir_np(&actions, directory)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // New session, and no inherited descriptors beyond the three opened above.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        var argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in argv { free(pointer) }
            for pointer in envp { free(pointer) }
        }

        var pid: pid_t = 0
        let code = posix_spawn(&pid, executable, &actions, &attributes, &argv, &envp)
        guard code == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        return pid
    }

    static func childEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        // Never let a task believe it is nested inside another Claude Code session.
        for key in ["CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SSE_PORT"] {
            env.removeValue(forKey: key)
        }
        // Apps launched from Finder get a bare PATH; give tasks the usual tool locations.
        let home = NSHomeDirectory()
        let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        let extra = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin",
                     "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        env["PATH"] = (existing + extra.filter { !existing.contains($0) }).joined(separator: ":")
        return env
    }

    private static func tail(of path: String, limit: Int = 1500) -> String {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return "" }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > limit ? "…" + String(trimmed.suffix(limit)) : trimmed
    }

    // MARK: - Notifications

    private var canNotify: Bool { Bundle.main.bundleIdentifier != nil }

    private func requestNotificationPermission() {
        guard canNotify else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notify(title: String, body: String, taskID: UUID) {
        guard canNotify, settings.notifications else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.userInfo = ["task": taskID.uuidString]
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
