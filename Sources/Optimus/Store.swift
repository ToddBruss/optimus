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
    /// Claude said or did something during the run, so its session holds more than the prompt.
    var sawOutput = false
    /// The account's usage limit turned this run away.
    var limit: RateLimitInfo?
}

/// Why a task's copy of its project couldn't be made.
struct GitFailure: Error {
    var message: String
    init(_ message: String) { self.message = message }
}

/// What a task has changed, for its Changes page.
struct TaskChanges: Equatable {
    var files: [Git.FileChange]
    /// Why nothing can be shown, when that is the case.
    var problem: String?
    /// For a task with a copy of its own: how many files differ from what was last applied.
    var unapplied = 0
    /// Files the task edited that are outside the repository, and so can't be compared.
    var outside = 0

    var additions: Int { files.reduce(0) { $0 + $1.additions } }
    var deletions: Int { files.reduce(0) { $0 + $1.deletions } }
}

enum ApplyOutcome: Equatable {
    case applied
    /// Nothing was changed: these files were also changed in the project, in the same places.
    case conflicts([String])
    /// Applied, with both versions left in these files for the user to choose between.
    case appliedWithConflicts([String])
    case failed(String)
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
        // Asking Claude Code for usage runs the real thing, which a test has no business doing.
        guard !creditsRefreshing, !Self.isUnderTest else { return }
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
    /// What is typed in the sidebar's search field. While it isn't empty, the results are shown.
    @Published var searchText = ""
    /// Asks the main window to put the cursor in the search field.
    let focusSearch = PassthroughSubject<Void, Never>()

    /// Where Optimus keeps its database, logs and attachments.
    /// True when the code is being run by its tests rather than as the app.
    nonisolated static let isUnderTest = NSClassFromString("XCTestCase") != nil

    nonisolated static let supportFolder: URL = {
        if let override = ProcessInfo.processInfo.environment["OPTIMUS_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        // Tests get a folder of their own, so they can never read or change real data.
        if isUnderTest {
            return FileManager.default.temporaryDirectory.appendingPathComponent("optimus-tests-\(UUID().uuidString)")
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
    /// The values those rows were written from, so one that hasn't changed isn't even encoded
    /// again. With thousands of tasks kept, encoding them all for every save is the whole cost.
    private var savedValues: [String: Any] = [:]
    /// How many records the last save had to encode. For tests.
    private(set) var encodedInLastSave = 0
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
        Git.environment = Self.childEnvironment()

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
        // A schedule saved before schedules had settings of their own ran with whatever its
        // project last used. It is given those now, so they stop changing underneath it.
        for index in schedules.indices where schedules[index].permissionMode == nil {
            guard let project = projects.first(where: { $0.id == schedules[index].projectID }) else { continue }
            schedules[index].permissionMode = project.defaultPermissionMode
            schedules[index].model = project.defaultModel
            schedules[index].effort = project.defaultEffort ?? ""
            repairedOnLoad = true
        }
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
        encodedInLastSave = 0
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
            savedValues = [:]
            if !saveFailureReported {
                saveFailureReported = true
                alert = "Optimus could not save its data: \(error.localizedDescription)"
            }
        }
    }

    private var saveFailureReported = false

    /// Writes only the rows that changed since the last save, and deletes rows that are gone.
    private func sync<T: Encodable & Equatable>(_ table: String, _ items: [(String, T)],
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
        var values = savedValues[table] as? [String: T] ?? [:]
        var live = Set<String>()
        for (id, item) in items {
            live.insert(id)
            // The same as when it was last written: nothing to encode, nothing to write.
            if known[id] != nil, values[id] == item { continue }
            encodedInLastSave += 1
            let body = String(decoding: try Self.encoder.encode(item), as: UTF8.self)
            if known[id] != body {
                try write(item, body)
                known[id] = body
            }
            values[id] = item
        }
        for id in known.keys where !live.contains(id) {
            try database.run("DELETE FROM \(table) WHERE id = ?", [id])
            known[id] = nil
            values[id] = nil
        }
        savedRows[table] = known
        savedValues[table] = values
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

    /// The tasks listed in a project. Archived ones are in the Archive instead.
    func tasks(for projectID: UUID) -> [AgentTask] {
        tasks.filter { $0.projectID == projectID && !$0.isArchived }.sorted { $0.createdAt > $1.createdAt }
    }

    /// The Archive's folders: one for each project with archived tasks, in the sidebar's order,
    /// each holding its tasks with the most recently archived first.
    var archiveFolders: [(project: Project, tasks: [AgentTask])] {
        sortedProjects.compactMap { project in
            let archived = tasks.filter { $0.projectID == project.id && $0.isArchived }
                .sorted { ($0.archivedAt ?? .distantPast) > ($1.archivedAt ?? .distantPast) }
            return archived.isEmpty ? nil : (project, archived)
        }
    }

    var archivedCount: Int { tasks.filter(\.isArchived).count }

    var runningCount: Int { tasks.filter { $0.status == .running }.count }
    var queuedCount: Int { tasks.filter { $0.status == .queued }.count }
    var attentionCount: Int {
        tasks.filter { task in
            !task.isArchived && (approvals[task.id] != nil
                || (task.unread && [.failed, .blocked, .interrupted].contains(task.status)))
        }.count
    }

    /// Finished tasks for the status lists: newest first, unless the user has dragged them around.
    /// Anything that finishes after a manual arrangement goes back on top.
    var recentTasks: [AgentTask] {
        let finished = tasks.filter { !$0.status.isActive && !$0.isArchived }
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
                    scheduleID: UUID? = nil, budgetUSD: Double? = nil, images: [String] = [],
                    isolate: Bool = false) -> UUID {
        var task = AgentTask(projectID: projectID, title: title ?? AgentTask.title(for: prompt))
        task.continuous = continuous
        task.maxIterations = max(1, maxIterations)
        task.permissionMode = permissionMode
        task.model = model
        task.effort = effort?.isEmpty == false ? effort : nil
        task.scheduleID = scheduleID
        task.budgetUSD = budgetUSD
        task.isolate = isolate ? true : nil
        task.pendingPrompts = [PendingPrompt(text: prompt, images: images.isEmpty ? nil : images)]
        tasks.append(task)
        transcripts[task.id] = []
        startQueued()
        return task.id
    }

    /// Queues another message for the task's session. It is sent as soon as the current run ends.
    func send(_ text: String, to id: UUID, images: [String] = []) {
        guard let i = index(id) else { return }
        unanswered.remove(id)
        // A task that is given more to do is no longer put away.
        if tasks[i].isArchived { unarchive(id) }
        ensureTranscript(id)
        tasks[i].pendingPrompts.append(PendingPrompt(text: text, images: images.isEmpty ? nil : images))
        tasks[i].updatedAt = Date()
        if tasks[i].status != .running {
            tasks[i].status = .queued
            tasks[i].finishedAt = nil
            tasks[i].iteration = 0
            tasks[i].retries = nil
            tasks[i].retryAt = nil
            tasks[i].waitingOnLimit = nil
            tasks[i].limitWaits = nil
            startQueued()
        } else if tasks[i].afterCompact != nil {
            // Only a compaction is running: the task itself was at rest, so this message gets
            // the same fresh start it would have had a moment later.
            tasks[i].iteration = 0
            tasks[i].retries = nil
        }
    }

    /// Takes back a message that hasn't been sent yet, and returns it. `index` is its place among
    /// everything waiting, including what Optimus itself has lined up.
    @discardableResult
    func cancelPending(at index: Int, in id: UUID) -> PendingPrompt? {
        guard let i = self.index(id), tasks[i].pendingPrompts.indices.contains(index),
              !tasks[i].pendingPrompts[index].auto else { return nil }
        let taken = tasks[i].pendingPrompts.remove(at: index)
        // A task that was only waiting to send it has nothing left to wait for.
        if tasks[i].status == .queued, tasks[i].pendingPrompts.isEmpty {
            tasks[i].retryAt = nil
            tasks[i].waitingOnLimit = nil
            tasks[i].status = tasks[i].afterCompact ?? .stopped
            tasks[i].afterCompact = nil
            tasks[i].finishedAt = Date()
        }
        return taken
    }

    /// True while the pass in progress is a compaction Optimus started, not work of the task's own.
    private func isCompacting(_ id: UUID) -> Bool {
        guard let task = task(id), task.status == .running, let tail = tails[id],
              tail.runIndex < task.runs.count else { return false }
        let run = task.runs[tail.runIndex]
        return run.auto && run.prompt == Self.compactPrompt
    }

    func stop(_ id: UUID) {
        guard let i = index(id) else { return }
        switch tasks[i].status {
        case .running:
            tails[id]?.stopRequested = true
            tails[id]?.stopRequestedAt = Date()
            tasks[i].activity = "Stopping…"
            // Stopping answers any question it was waiting on.
            approvals[id] = nil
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
            // With only a compaction waiting, the task itself had already finished: it keeps
            // that outcome.
            let finished = tasks[i].pendingPrompts.allSatisfy { $0.auto && $0.text == Self.compactPrompt }
                ? tasks[i].afterCompact : nil
            tasks[i].pendingPrompts.removeAll()
            tasks[i].retryAt = nil
            tasks[i].waitingOnLimit = nil
            tasks[i].status = finished ?? .stopped
            tasks[i].afterCompact = nil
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
        // A compaction under way is not work to carry on with: when it ends, the session it was
        // shrinking is dropped as well, as it would have been had nothing been running.
        let compacting = !stopping && isCompacting(id)
        if compacting { clearWhenStopped.insert(id) }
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
            // The new session holds no unanswered request for the next message to warn about.
            tasks[i].cutOff = nil
            releaseProcess(id)
        }
        tasks[i].summary = nil
        tasks[i].lastMessage = ""
        tasks[i].unread = false
        transcripts[id] = [TranscriptEvent(kind: .note(running && !stopping && !compacting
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
        approvals[id] = nil
        unanswered.remove(id)
        preparing.remove(id)
        if let copy = tasks[i].worktree {
            // Its own copy of the project goes with it. This waits its turn behind the process
            // being told to stop, which is still using the folder.
            removeCopy(copy, after: .seconds(2))
        }
        try? FileManager.default.removeItem(at: logsDir.appendingPathComponent(id.uuidString))
        ImageAttachment.remove(tasks[i].runs.flatMap { $0.images ?? [] } + tasks[i].pendingPrompts.flatMap { $0.images ?? [] })
        tasks.remove(at: i)
        if settings.recentOrder?.contains(id) == true { settings.recentOrder?.removeAll { $0 == id } }
        if selectedTaskID == id { selectedTaskID = nil }
    }

    // MARK: - Archive

    /// True when the task has nothing of its own left to do. Tidying its history doesn't count.
    func isAtRest(_ task: AgentTask) -> Bool {
        guard task.status.isActive else { return true }
        return task.afterCompact != nil
            && task.pendingPrompts.allSatisfy { $0.auto && $0.text == Self.compactPrompt }
    }

    /// Moves a task out of its project's list and into the Archive, under a folder for that
    /// project. Nothing about the task is lost, and it can be put back.
    @discardableResult
    func archive(_ id: UUID) -> Bool {
        guard let i = index(id), !tasks[i].isArchived else { return false }
        guard isAtRest(tasks[i]) else {
            alert = "“\(tasks[i].title)” is still working. Stop it or let it finish, then archive it."
            return false
        }
        tasks[i].archivedAt = Date()
        tasks[i].unread = false
        if settings.recentOrder?.contains(id) == true { settings.recentOrder?.removeAll { $0 == id } }
        if selectedTaskID == id { selectedTaskID = nil }
        return true
    }

    /// Archives every task in a project that finished its work. Tasks that failed, stopped or
    /// are waiting on you stay, since those still want looking at. Returns how many were moved.
    @discardableResult
    func archiveFinished(in projectID: UUID) -> Int {
        let finished = tasks.filter { $0.projectID == projectID && $0.status == .completed && !$0.isArchived }
        return finished.filter { archive($0.id) }.count
    }

    /// Keeps a schedule's runs from piling up in its project: all but its newest few finished
    /// ones are archived, if the schedule asks for that.
    private func tidyRuns(of scheduleID: UUID?) {
        guard let scheduleID, let keep = schedules.first(where: { $0.id == scheduleID })?.keepRuns, keep >= 0 else { return }
        let finished = tasks.filter { $0.scheduleID == scheduleID && $0.status == .completed && !$0.isArchived }
            .sorted { ($0.finishedAt ?? $0.updatedAt) > ($1.finishedAt ?? $1.updatedAt) }
        for task in finished.dropFirst(keep) { archive(task.id) }
    }

    /// Puts an archived task back in its project's list.
    @discardableResult
    func unarchive(_ id: UUID) -> Bool {
        guard let i = index(id), tasks[i].isArchived else { return false }
        tasks[i].archivedAt = nil
        // Keep it on screen: it has just left the list it was selected in.
        if selectedTaskID == id, selection == .archive { selection = .project(tasks[i].projectID) }
        return true
    }

    /// A task dropped on a project in the sidebar: put back if that is where it belongs.
    /// A task stays with the folder its session worked in, so it can't go to another project.
    @discardableResult
    func restore(_ id: UUID, to projectID: UUID) -> Bool {
        guard let task = task(id) else { return false }
        guard task.projectID == projectID else {
            let home = project(task.projectID)?.name ?? "another project"
            alert = "“\(task.title)” belongs to \(home). A task stays with the folder it worked in, so it can't be moved to another project."
            return false
        }
        return unarchive(id)
    }

    // MARK: - Questions from a running task

    /// What each task is waiting to be told it may do. Not saved: a question can only be
    /// answered by the Optimus that was asked it.
    @Published var approvals: [UUID: ApprovalRequest] = [:]
    /// Tasks whose last question nobody answered in time. Their next ones are refused at once,
    /// until someone looks at the task or sends it a message.
    private var unanswered: Set<UUID> = []
    /// A wait in seconds that stands in for the setting, for tests.
    nonisolated(unsafe) static var approvalWaitOverride: TimeInterval?

    /// How long a question waits before it is refused for want of an answer. Nil means for ever.
    private var approvalWait: TimeInterval? {
        if let override = Self.approvalWaitOverride { return override }
        return settings.approvalMinutes < 0 ? nil : Double(settings.approvalMinutes) * 60
    }

    /// When the task's question will be refused if it isn't answered.
    func approvalDeadline(for id: UUID) -> Date? {
        guard let request = approvals[id], let wait = approvalWait else { return nil }
        return request.askedAt.addingTimeInterval(wait)
    }

    private func checkApprovals() {
        guard !approvals.isEmpty else { return }
        let now = Date()
        for id in Array(approvals.keys) {
            if let deadline = approvalDeadline(for: id), deadline <= now {
                unanswered.insert(id)
                answerApproval(id, allow: false, unattended: true)
            }
        }
    }

    /// Answers the question a task is waiting on. `always` also keeps the answer: for the rest
    /// of this process and, for a tool from an MCP server, in the project's allowed tools.
    /// `unattended` is a refusal because nobody answered, worded as Claude Code would have.
    func answerApproval(_ id: UUID, allow: Bool, always: Bool = false, unattended: Bool = false) {
        guard let request = approvals.removeValue(forKey: id), let process = live[id] else { return }
        if !unattended { unanswered.remove(id) }
        var response: [String: Any]
        if allow {
            response = ["behavior": "allow",
                        "updatedInput": (try? JSONSerialization.jsonObject(with: Data(request.input.utf8))) ?? [String: Any]()]
            if always {
                // Claude Code's own suggestion for covering this from now on, kept to this
                // session rather than written into the project's settings.
                if let text = request.suggestions,
                   let suggested = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]], !suggested.isEmpty {
                    response["updatedPermissions"] = suggested.map { rule in rule.merging(["destination": "session"]) { _, new in new } }
                }
                if request.server != nil, let p = projects.firstIndex(where: { $0.id == task(id)?.projectID }),
                   !ToolRule.isCovered(request.tool, by: projects[p].allowedTools ?? []) {
                    projects[p].allowedTools = (projects[p].allowedTools ?? []) + [request.tool]
                }
            }
        } else if unattended {
            // The same words an unasked refusal uses, so the task's page still offers to allow
            // it and retry once someone is back.
            response = ["behavior": "deny", "message": request.server != nil
                ? "Claude requested permissions to use \(request.tool), but you haven't granted it yet."
                : "This command requires approval, and nobody was available to give it."]
        } else {
            response = ["behavior": "deny", "message": "The user declined this. Don't try it again another way; carry on without it, or say what you can't do as a result."]
        }
        let envelope: [String: Any] = ["type": "control_response",
                                       "response": ["subtype": "success", "request_id": request.id, "response": response]]
        guard let data = try? JSONSerialization.data(withJSONObject: envelope) else { return }
        let input = process.input
        inputQueue.async { try? input.write(contentsOf: data + [0x0A]) }
        if let i = index(id), tasks[i].status == .running { tasks[i].activity = allow ? "Working…" : "Carrying on without it…" }
    }

    // MARK: - A copy of its own, and what a task changed

    /// Tasks whose copy of the project is being made.
    private var preparing: Set<UUID> = []

    /// The folder a task's process runs in: its own copy of the project if it has one.
    func workingDirectory(for task: AgentTask, in project: Project) -> String {
        task.worktree?.directory ?? project.path
    }

    private var worktreesDir: URL { supportDir.appendingPathComponent("worktrees") }

    /// Deletes a task's copy of its project. Only ever a folder Optimus made, in its own
    /// worktrees folder: a record that points anywhere else is left well alone.
    private func removeCopy(_ copy: TaskWorktree, after delay: Duration = .zero) {
        let home = worktreesDir.standardizedFileURL.path + "/"
        guard URL(fileURLWithPath: copy.root).standardizedFileURL.path.hasPrefix(home) else { return }
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: delay)
            Git.removeWorktree(repo: copy.repo, at: copy.root, branch: copy.branch, base: copy.base)
        }
    }

    /// Makes the task a copy of its project to work in: the files as they are now, uncommitted
    /// changes included, checked out on a branch of their own. The task starts once it exists.
    private func prepareWorktree(_ id: UUID) {
        guard !preparing.contains(id), let i = index(id) else { return }
        guard let project = project(tasks[i].projectID) else {
            failBeforeStart(id, "The project for this task no longer exists.")
            return
        }
        preparing.insert(id)
        tasks[i].activity = "Making its own copy of the project…"
        let title = tasks[i].title
        let short = String(id.uuidString.prefix(8)).lowercased()
        let folder = worktreesDir.appendingPathComponent("\(project.name)-\(short)").path
        let path = project.path
        Task.detached(priority: .userInitiated) {
            let result = Self.makeWorktree(of: path, at: folder, title: title, suffix: String(short.prefix(4)))
            await MainActor.run { AppStore.shared.finishPreparing(id, result) }
        }
    }

    private nonisolated static func makeWorktree(of path: String, at folder: String, title: String,
                                                 suffix: String) -> Result<TaskWorktree, GitFailure> {
        guard let location = Git.location(of: path) else {
            return .failure(GitFailure("\((path as NSString).abbreviatingWithTildeInPath) is not in a git repository, so this task can't be given a copy of its own."))
        }
        let snapshot = Git.snapshotCommit(of: location.root, message: "Optimus: the project as it was when “\(title)” began")
        guard let base = snapshot.commit else {
            return .failure(GitFailure("Could not take a snapshot of the project. \(snapshot.error ?? "")"))
        }
        let branch = Git.branchName(for: title, suffix: suffix)
        if let problem = Git.addWorktree(repo: location.root, at: folder, branch: branch, from: base) {
            return .failure(GitFailure("Could not make a copy of the project. \(problem)"))
        }
        let directory = location.prefix.isEmpty ? folder : folder + "/" + location.prefix.dropLast()
        // Claude Code's local settings are usually ignored by git, so they aren't in the copy.
        // Without them the task would lose the permissions set up for this project.
        for name in [".claude/settings.local.json", "CLAUDE.local.md"] {
            let from = path + "/" + name, to = directory + "/" + name
            guard FileManager.default.fileExists(atPath: from), !FileManager.default.fileExists(atPath: to) else { continue }
            try? FileManager.default.createDirectory(atPath: (to as NSString).deletingLastPathComponent,
                                                     withIntermediateDirectories: true)
            try? FileManager.default.copyItem(atPath: from, toPath: to)
        }
        return .success(TaskWorktree(repo: location.root, root: folder, directory: directory, branch: branch, base: base))
    }

    private func finishPreparing(_ id: UUID, _ result: Result<TaskWorktree, GitFailure>) {
        // The task was deleted while its copy was being made: take the copy away again.
        guard preparing.remove(id) != nil, let i = index(id) else {
            if case .success(let copy) = result { removeCopy(copy) }
            return
        }
        tasks[i].activity = ""
        switch result {
        case .success(let copy):
            tasks[i].worktree = copy
            startQueued()
        case .failure(let failure):
            failBeforeStart(id, failure.message)
        }
    }

    /// Ends a task that could not be given what it needs to begin.
    private func failBeforeStart(_ id: UUID, _ message: String) {
        guard let i = index(id) else { return }
        ensureTranscript(id)
        if !tasks[i].pendingPrompts.isEmpty {
            let pending = tasks[i].pendingPrompts.removeFirst()
            transcripts[id, default: []] += Self.promptEvents(pending.text, auto: pending.auto, images: pending.images)
        }
        tasks[i].status = .failed
        tasks[i].finishedAt = Date()
        tasks[i].activity = ""
        tasks[i].lastMessage = message
        tasks[i].unread = !(selectedTaskID == id && selection == .project(tasks[i].projectID))
        transcripts[id, default: []].append(TranscriptEvent(kind: .error(message)))
    }

    /// Notes where the project stands as a task begins in it, so what the task changes can be
    /// told apart from what was already there. Does nothing for a folder git doesn't track.
    private func recordStart(_ id: UUID, in path: String) {
        Task.detached(priority: .userInitiated) {
            guard let location = Git.location(of: path), let tree = Git.snapshotTree(of: location.root) else { return }
            let start = TaskStart(repo: location.root, tree: tree, head: Git.head(in: location.root))
            await MainActor.run {
                let store = AppStore.shared
                if let i = store.index(id), store.tasks[i].start == nil { store.tasks[i].start = start }
            }
        }
    }

    /// The whole of a tool result that the transcript shows cut short, read back from the logs.
    func fullResult(of toolUseID: String, in taskID: UUID) async -> String? {
        guard let task = task(taskID) else { return nil }
        var seen = Set<String>()
        let logs = task.runs.map(\.logPath).filter { seen.insert($0).inserted }
        return await Task.detached(priority: .userInitiated) {
            for path in logs.reversed() {
                if let found = StreamParser.fullToolResult(toolUseID, inLog: path) { return found }
            }
            return nil
        }.value
    }

    /// The files a task has changed through Claude Code's editing tools, as full paths.
    func editedFiles(for id: UUID) -> [String] {
        ensureTranscript(id)
        var seen = Set<String>()
        return (transcripts[id] ?? []).toolCalls.compactMap { call -> String? in
            guard let path = call.editedFile, seen.insert(path).inserted else { return nil }
            return path
        }
    }

    /// What a task has changed. For one with a copy of its own that is everything different in
    /// the copy; for one working in the project itself, the files it edited, compared with how
    /// they were when it began.
    func changes(for id: UUID) async -> TaskChanges {
        guard let task = task(id) else { return TaskChanges(files: [], problem: "This task no longer exists.") }
        if let copy = task.worktree {
            return await Task.detached(priority: .userInitiated) {
                guard FileManager.default.fileExists(atPath: copy.root) else {
                    return TaskChanges(files: [], problem: "This task's own copy of the project is missing.")
                }
                guard let tree = Git.snapshotTree(of: copy.root),
                      let files = Git.changes(in: copy.root, from: copy.base, to: tree) else {
                    return TaskChanges(files: [], problem: "Could not read the changes from git.")
                }
                var pending = files.count
                if let applied = copy.appliedTree {
                    pending = applied == tree ? 0 : (Git.changes(in: copy.root, from: applied, to: tree)?.count ?? files.count)
                }
                return TaskChanges(files: files, unapplied: pending)
            }.value
        }
        guard let start = task.start else { return TaskChanges(files: [], problem: "This folder isn't tracked by git, so there is nothing to compare against.") }
        let edited = editedFiles(for: id)
        return await Task.detached(priority: .userInitiated) {
            // Paths as git names them: relative to the repository's top folder.
            let root = URL(fileURLWithPath: start.repo).resolvingSymlinksInPath().path + "/"
            let paths = edited.compactMap { path -> String? in
                let full = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                return full.hasPrefix(root) ? String(full.dropFirst(root.count)) : nil
            }
            let outside = edited.count - paths.count
            guard !paths.isEmpty else { return TaskChanges(files: [], outside: outside) }
            let from = Git.exists(start.tree, in: start.repo) ? start.tree : start.head
            guard let from, let tree = Git.snapshotTree(of: start.repo),
                  let files = Git.changes(in: start.repo, from: from, to: tree, paths: paths) else {
                return TaskChanges(files: [], problem: "Could not read the changes from git.", outside: outside)
            }
            return TaskChanges(files: files, outside: outside)
        }.value
    }

    /// Copies what a task did in its own copy into the project's files. Only what is new since
    /// the last time is sent. Returns what to tell the user.
    func applyChanges(of id: UUID, markingConflicts: Bool = false) async -> ApplyOutcome {
        guard let copy = task(id)?.worktree else { return .failed("This task has no copy of its own.") }
        let outcome: (Git.Applied, String?) = await Task.detached(priority: .userInitiated) {
            guard let tree = Git.snapshotTree(of: copy.root) else { return (.failed("Could not read the task's copy of the project."), nil) }
            let from = copy.appliedTree.flatMap { Git.exists($0, in: copy.repo) ? $0 : nil } ?? copy.base
            if from == tree { return (.clean, tree) }
            return (Git.apply(from: from, to: tree, in: copy.repo, markingConflicts: markingConflicts), tree)
        }.value
        func record() {
            guard let i = index(id), let tree = outcome.1 else { return }
            tasks[i].worktree?.appliedTree = tree
            tasks[i].worktree?.appliedAt = Date()
        }
        switch outcome.0 {
        case .clean:
            record()
            return .applied
        case .conflicts(let files):
            if markingConflicts { record() }
            return markingConflicts ? .appliedWithConflicts(files) : .conflicts(files)
        case .failed(let message):
            return .failed(message)
        }
    }

    /// Signals a task's process and whatever it started. Each task leads its own process group;
    /// one started by an older build does not, and the group signal simply finds nothing.
    private static func signal(_ pid: pid_t, _ sig: Int32) {
        guard pid > 1 else { return }
        if kill(-pid, sig) != 0 { kill(pid, sig) }
    }

    func reveal(_ id: UUID) {
        guard let task = task(id) else { return }
        // Going to a task leaves any search behind, or its results would stay in the way.
        searchText = ""
        selection = task.isArchived ? .archive : .project(task.projectID)
        selectedTaskID = id
    }

    func markRead(_ id: UUID) {
        // Someone is looking at the task again, so its questions are worth asking again.
        unanswered.remove(id)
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
        let body = "#!/bin/zsh\ncd \(shellQuote(workingDirectory(for: task, in: project))) && exec \(shellQuote(claude)) --resume \(shellQuote(sid))\n"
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

    /// How many times running a task may wait out the usage limit before it is left as failed.
    static let maxLimitWaits = 8
    /// How long after the limit's reset time a task starts again, to be clear of it.
    nonisolated(unsafe) static var limitMargin: TimeInterval = 60

    /// When to try again after a failed pass, if what stopped it was the account's usage limit;
    /// nil for any other failure. `limit` is what Claude Code reported during the pass.
    nonisolated static func limitReset(resultText: String?, limit: RateLimitInfo?, now: Date) -> Date? {
        var limited = false
        var reset: Date?
        if let limit, limit.status == "rejected" {
            limited = true
            reset = limit.resetsAt
        }
        if let text = resultText {
            let lower = text.lowercased()
            // Older versions end the message with the reset time: "…usage limit reached|1760000000".
            if lower.contains("limit reached"), let bar = text.lastIndex(of: "|"),
               let epoch = Double(text[text.index(after: bar)...].trimmingCharacters(in: .whitespacesAndNewlines)),
               epoch > 1_000_000_000 {
                limited = true
                reset = reset ?? Date(timeIntervalSince1970: epoch)
            }
            if lower.contains("usage limit") || lower.contains("hit your limit")
                || (lower.contains("limit reached") && lower.contains("reset")) { limited = true }
        }
        guard limited else { return nil }
        // With no time given, or one already past, look again in half an hour.
        guard let reset, reset > now else { return now.addingTimeInterval(30 * 60) }
        return reset.addingTimeInterval(limitMargin)
    }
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
    nonisolated static let compactPrompt = "/compact"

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

    func setIsolateTasks(_ on: Bool, for projectID: UUID) {
        guard let i = projects.firstIndex(where: { $0.id == projectID }) else { return }
        projects[i].isolateTasks = on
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
        for call in Self.latestPass(of: events).toolCalls {
            if let tool = call.deniedTool, !ToolRule.isCovered(tool, by: allowed), !blocked.contains(tool) {
                blocked.append(tool)
            }
        }
        return blocked
    }

    /// How many other calls (mostly shell commands) the latest pass had refused by a permission check.
    func refusedCommandCount(for id: UUID) -> Int {
        guard let events = transcripts[id] else { return 0 }
        return Self.latestPass(of: events).toolCalls.filter { $0.isPermissionRefusal && $0.deniedTool == nil }.count
    }

    /// What has happened since the prompt that began the latest pass.
    private static func latestPass(of events: [TranscriptEvent]) -> [TranscriptEvent] {
        guard let start = events.lastIndex(where: startsLatestPass) else { return events }
        return Array(events[(start + 1)...])
    }

    /// True for the prompt that began the latest pass. A compaction Optimus added after it is
    /// passed over, so what that pass was refused is still found once its history is compacted.
    private static func startsLatestPass(_ event: TranscriptEvent) -> Bool {
        guard case .userPrompt(let text, let auto) = event.kind else { return false }
        return !(auto && text == compactPrompt)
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

    /// Takes effect from the task's next pass or message, which starts Claude Code afresh on
    /// the same session.
    func setModel(_ model: String, for id: UUID) {
        guard let i = index(id), tasks[i].model != model else { return }
        tasks[i].model = model
        rememberChoices(model: model, in: tasks[i].projectID)
    }

    /// Changes whether a task keeps going by itself, and within what limits. Turning it on for
    /// a task that is running takes effect when the pass under way ends.
    func setContinuous(_ on: Bool, passes: Int, budget: Double?, for id: UUID) {
        guard let i = index(id) else { return }
        tasks[i].continuous = on
        tasks[i].maxIterations = max(1, passes)
        tasks[i].budgetUSD = on ? budget.flatMap { $0 > 0 ? $0 : nil } : nil
        if !on {
            // Nothing more is to be started on its behalf.
            tasks[i].pendingPrompts.removeAll { $0.auto && $0.text == Self.continuePrompt }
            if tasks[i].status == .queued, tasks[i].pendingPrompts.isEmpty {
                tasks[i].status = .stopped
                tasks[i].finishedAt = Date()
            }
        }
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

    private nonisolated static func promptEvents(_ text: String, auto: Bool, images: [String]?) -> [TranscriptEvent] {
        var events = [TranscriptEvent(kind: .userPrompt(text, auto: auto))]
        if let images, !images.isEmpty { events.append(TranscriptEvent(kind: .attachments(images))) }
        return events
    }

    /// When each transcript was last wanted, so ones nobody is reading can be let go.
    private var transcriptUsed: [UUID: Date] = [:]

    func ensureTranscript(_ id: UUID) {
        transcriptUsed[id] = Date()
        guard transcripts[id] == nil, let task = task(id) else { return }
        var events: [TranscriptEvent] = []
        for run in task.runs { Self.appendRun(run, into: &events) }
        transcripts[id] = events
    }

    /// Reads a task's transcript back from its logs for showing, without holding up the window
    /// while it does: a long task's logs run to many megabytes.
    func loadTranscript(_ id: UUID) async {
        transcriptUsed[id] = Date()
        guard transcripts[id] == nil, let runs = task(id)?.runs else { return }
        let events = await Task.detached(priority: .userInitiated) { () -> [TranscriptEvent] in
            var events: [TranscriptEvent] = []
            for run in runs { Self.appendRun(run, into: &events) }
            return events
        }.value
        // If the task was started, cleared or deleted meanwhile, whatever did that knows better.
        if transcripts[id] == nil, task(id) != nil { transcripts[id] = events }
    }

    /// Lets go of transcripts that are not on screen and belong to tasks that finished a while
    /// ago. They are read back from the logs when next wanted.
    func releaseIdleTranscripts(unusedFor interval: TimeInterval = 300) {
        let cutoff = Date().addingTimeInterval(-interval)
        for id in Array(transcripts.keys) where id != selectedTaskID {
            // One with no run yet holds things that are in no log, so it is kept.
            guard let task = task(id), !task.status.isActive, !task.runs.isEmpty,
                  (transcriptUsed[id] ?? .distantPast) <= cutoff, (task.finishedAt ?? .distantPast) <= cutoff else { continue }
            transcripts[id] = nil
            transcriptUsed[id] = nil
        }
    }

    /// How much room Optimus's logs and task copies take up, in bytes. Slow: call it off the main thread.
    nonisolated static func storageUsed() -> Int64 {
        var total: Int64 = 0
        for name in ["logs", "worktrees", "attachments"] {
            let folder = supportFolder.appendingPathComponent(name)
            guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { continue }
            for case let file as URL in files {
                total += Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
            }
        }
        return total
    }

    private nonisolated static func appendRun(_ run: RunRecord, into events: inout [TranscriptEvent]) {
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
        checkApprovals()
        if tickCount % 10 == 0 { checkSchedules() }
        if tickCount % 600 == 0, tasks.contains(where: { $0.status == .running }) { refreshCredits() }
        if tickCount % 120 == 0 { releaseIdleTranscripts() }
        if tickCount % 4 == 0 {
            if dirty { saveNow() }
            updateActivity()
            updateDockBadge()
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
        // Have Claude Code put its permission questions to Optimus, which shows them, rather
        // than refuse on the spot. Modes that never ask have no questions to put.
        if settings.approvalMinutes != 0, ![.dontAsk, .bypassPermissions].contains(task.permissionMode) {
            args += ["--permission-prompt-tool", "stdio"]
        }
        // Everything that is fixed for the life of a process, and so decides whether one can be reused.
        var fixed = [claude, workingDirectory(for: task, in: project)] + args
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
              let claude = resolveClaudePath(), let project = project(task.projectID) else { return }
        let directory = workingDirectory(for: task, in: project)
        guard FileManager.default.fileExists(atPath: directory) else { return }
        let plan = launchPlan(for: task, in: project, claude: claude)
        if var process = try? openProcess(for: id, run: task.runs.count, args: plan.args, signature: plan.signature,
                                          claude: claude, directory: directory) {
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
        // A task that is to work in its own copy waits here until the copy has been made.
        if tasks[i].isolate == true, tasks[i].worktree == nil {
            prepareWorktree(id)
            return false
        }
        ensureTranscript(id)
        let pending = tasks[i].pendingPrompts.removeFirst()
        let task = tasks[i]
        let compacting = pending.auto && pending.text == Self.compactPrompt

        func fail(_ message: String) -> Bool {
            if compacting {
                // A compaction that can't be started is let go: the task keeps the outcome it
                // had, and anything waiting behind it gets its own turn, and its own error.
                tasks[i].status = tasks[i].pendingPrompts.isEmpty ? (tasks[i].afterCompact ?? .completed) : .queued
                tasks[i].afterCompact = nil
                return false
            }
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
        let directory = workingDirectory(for: task, in: project)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDir), isDir.boolValue else {
            return fail(task.worktree == nil
                ? "The project folder \(project.displayPath) is missing."
                : "This task's own copy of the project is missing from \((directory as NSString).abbreviatingWithTildeInPath).")
        }
        if task.worktree == nil, task.start == nil, task.runs.isEmpty { recordStart(id, in: project.path) }

        let n = task.runs.count
        let (args, signature) = launchPlan(for: task, in: project, claude: claude)

        var outgoing = pending.text
        if task.cutOff == true, !compacting {
            // A skill or command is only recognised at the very start of a message, so one
            // goes as it was typed, without the note in front of it.
            if !outgoing.hasPrefix("/") {
                outgoing = "[The previous request was stopped before it finished. Do not continue it unless this message asks you to.]\n\n" + outgoing
            }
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
                                          claude: claude, directory: directory)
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
        tasks[i].waitingOnLimit = nil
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
            tail.sawOutput = true
            task.lastMessage = String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(240))
            task.activity = "Writing…"
        case .thinking:
            tail.sawOutput = true
            task.activity = "Thinking…"
        case .toolUse(let call):
            tail.sawOutput = true
            task.activity = call.summary.isEmpty ? call.name : "\(call.name): \(call.summary)"
        case .toolResult(let toolUse, _, _):
            // The call a question was about has been settled some other way.
            if let asked = approvals[task.id], asked.toolUseID == toolUse { approvals[task.id] = nil }
        case .approval(let request):
            // Only a process whose input Optimus holds can be answered. One adopted after a
            // relaunch has no one on the other end, and Claude Code has already refused for it.
            guard tail.ownChild, live[task.id] != nil else { break }
            if unanswered.contains(task.id) {
                // The last question went unanswered: nobody is there, so don't hold the task up again.
                approvals[task.id] = request
                answerApproval(task.id, allow: false, unattended: true)
                break
            }
            approvals[task.id] = request
            task.activity = "Waiting for your OK: \(request.tool) \(request.summary)"
            notify(title: "Asking to use \(ToolRule.label(request.tool)): \(task.title)", body: request.summary,
                   taskID: task.id, category: NotificationAction.approveCategory)
        case .approvalWithdrawn(let request):
            if approvals[task.id]?.id == request { approvals[task.id] = nil }
        case .context(let tokens):
            task.contextTokens = tokens
        case .nested(_, let inner):
            // A subagent at work is worth showing, but what it says is addressed to the task,
            // not to the reader, so it doesn't stand as the task's latest message.
            tail.sawOutput = true
            if case .toolUse(let call) = inner {
                task.activity = "Subagent · " + (call.summary.isEmpty ? call.name : "\(call.name): \(call.summary)")
            }
        case .rateLimit(var info):
            if info.status == "rejected" { tail.limit = info }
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
        approvals[id] = nil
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
            if clearWhenStopped.remove(id) != nil { clearHistory(id) }
            startQueued()
            return
        }

        if tail.stopRequested {
            // An interrupted pass reports itself as an error; that isn't news to whoever stopped it.
            if let last = events.last, case .result(let info) = last.kind, info.isError { events.removeLast() }
            task.runs[tail.runIndex].stopped = true
            // Stopping a compaction stops only that: a task that had finished keeps its outcome.
            let compaction = run.auto && run.prompt == Self.compactPrompt && task.pendingPrompts.allSatisfy(\.auto)
            task.status = (compaction ? task.afterCompact : nil) ?? .stopped
            task.afterCompact = nil
            task.pendingPrompts.removeAll { $0.auto }
        } else if let result = tail.result, !result.isError {
            task.retries = nil
            task.limitWaits = nil
            let summary = StreamParser.stripMarkers(result.text)
            if !summary.isEmpty { task.summary = String(summary.prefix(1500)) }
            if !task.pendingPrompts.isEmpty {
                // Something is already waiting to be sent, which may be exactly what unblocks it.
                task.status = .queued
            } else if StreamParser.hasMarker(Self.blockedMarker, in: result.text) {
                task.status = .blocked
                notify = "Needs you"
            } else if task.continuous && !StreamParser.hasMarker(Self.completeMarker, in: result.text) {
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

            let attempt = task.retries ?? 0
            if let reset = Self.limitReset(resultText: tail.result?.text, limit: tail.limit, now: now),
               (task.limitWaits ?? 0) < Self.maxLimitWaits {
                // The account's usage limit, not a fault: nothing will work until it resets, and
                // then everything will. Any task waits it out, and it isn't a strike against it.
                task.limitWaits = (task.limitWaits ?? 0) + 1
                task.retryAt = reset
                task.waitingOnLimit = true
                // A run turned away before Claude did anything left nothing to pick back up, so
                // it is asked the same thing again.
                task.pendingPrompts.insert(tail.sawOutput
                    ? PendingPrompt(text: Self.retryPrompt, auto: true)
                    : PendingPrompt(text: run.prompt, auto: true, images: run.images), at: 0)
                task.status = .queued
                events.append(TranscriptEvent(kind: .note(
                    "The usage limit was reached. Optimus will carry on at \(formatWhen(reset)), once it has reset. Send a message to try sooner.")))
                // One notice is enough when several tasks run into the limit together.
                let alreadyWaiting = tasks.contains { $0.id != id && $0.waitingOnLimit == true && $0.status == .queued }
                notify = alreadyWaiting ? nil : "Waiting for the usage limit"
            } else if task.continuous, task.sessionID != nil, attempt < Self.retryDelays.count {
                // A long-running task shouldn't die on one bad pass (network drop, crash): wait,
                // then pick the same session back up. Three strikes and it really has failed.
                let wait = Self.retryDelays[attempt]
                task.retries = attempt + 1
                task.retryAt = now.addingTimeInterval(wait)
                task.pendingPrompts.insert(PendingPrompt(text: Self.retryPrompt, auto: true), at: 0)
                task.status = .queued
                events.append(TranscriptEvent(kind: .note(
                    "Optimus will try again at \(formatWhen(task.retryAt!)) (attempt \(attempt + 1) of \(Self.retryDelays.count)).")))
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
        // A task resting at its spend limit isn't charged for one: only with more work waiting.
        let spent = task.budgetUSD.map { task.costUSD >= $0 } ?? false
        if limit > 0, (task.contextTokens ?? 0) > limit, !tail.stopRequested, !spent || task.status == .queued,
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
        if task.status == .completed { tidyRuns(of: task.scheduleID) }
        startQueued()
    }

    // MARK: - Schedules

    private func checkSchedules() {
        let now = Date()
        for i in schedules.indices where schedules[i].enabled && schedules[i].nextRun <= now {
            let schedule = schedules[i]
            schedules[i].nextRun = schedule.next(after: now)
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
        // The schedule's own settings. One saved before it had any follows the project's.
        return createTask(projectID: project.id, prompt: schedule.prompt, continuous: schedule.continuous,
                          maxIterations: schedule.maxIterations ?? 10,
                          permissionMode: schedule.permissionMode ?? project.defaultPermissionMode,
                          model: schedule.model ?? project.defaultModel,
                          effort: schedule.effort ?? project.defaultEffort,
                          title: "\(schedule.name) · \(stamp)", scheduleID: schedule.id,
                          budgetUSD: schedule.continuous ? schedule.budgetUSD : nil,
                          isolate: schedule.isolate ?? false)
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

    private var canNotify: Bool { Bundle.main.bundleIdentifier != nil && !Self.isUnderTest }

    private func requestNotificationPermission() {
        guard canNotify else { return }
        let reply = UNTextInputNotificationAction(identifier: NotificationAction.reply, title: "Reply",
                                                  textInputButtonTitle: "Send", textInputPlaceholder: "Message for Claude")
        let resume = UNNotificationAction(identifier: NotificationAction.resume, title: "Resume")
        let allow = UNNotificationAction(identifier: NotificationAction.allow, title: "Allow These Tools & Retry")
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: NotificationAction.replyCategory, actions: [reply], intentIdentifiers: []),
            UNNotificationCategory(identifier: NotificationAction.resumeCategory, actions: [resume, reply], intentIdentifiers: []),
            UNNotificationCategory(identifier: NotificationAction.allowCategory, actions: [allow, reply], intentIdentifiers: []),
            UNNotificationCategory(identifier: NotificationAction.approveCategory, actions: [
                UNNotificationAction(identifier: NotificationAction.approve, title: "Allow"),
                UNNotificationAction(identifier: NotificationAction.deny, title: "Deny"),
            ], intentIdentifiers: []),
        ])
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    enum NotificationAction {
        static let reply = "optimus.reply", resume = "optimus.resume", allow = "optimus.allow"
        static let approve = "optimus.approve", deny = "optimus.deny"
        static let replyCategory = "optimus.task", resumeCategory = "optimus.task.resume", allowCategory = "optimus.task.tools"
        static let approveCategory = "optimus.task.approve"
    }

    /// Which buttons a task's notification gets: what would most likely move it on.
    func notificationCategory(for id: UUID) -> String {
        guard let task = task(id) else { return NotificationAction.replyCategory }
        if !blockedTools(for: id).isEmpty { return NotificationAction.allowCategory }
        if [.failed, .interrupted, .stopped].contains(task.status), task.sessionID != nil { return NotificationAction.resumeCategory }
        return NotificationAction.replyCategory
    }

    /// Does what a button on a task's notification asks, without bringing Optimus forward.
    func handleNotification(action: String, taskID: UUID, text: String?) {
        guard let task = task(taskID) else { return }
        switch action {
        case NotificationAction.reply:
            let message = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !message.isEmpty { send(message, to: taskID) }
        case NotificationAction.resume:
            if !task.status.isActive, task.sessionID != nil { send("Continue where you left off.", to: taskID) }
        case NotificationAction.allow:
            // Only the tools that were refused, as "Only These Tools" does in the window.
            let tools = blockedTools(for: taskID)
            if !tools.isEmpty { allow(tools, andRetry: taskID) }
        case NotificationAction.approve:
            answerApproval(taskID, allow: true)
        case NotificationAction.deny:
            answerApproval(taskID, allow: false)
        default:
            break
        }
        markRead(taskID)
    }

    /// Shows how many tasks are waiting on the user, on the Dock icon.
    private func updateDockBadge() {
        guard !Self.isUnderTest else { return }
        let label = attentionCount > 0 ? "\(attentionCount)" : nil
        if NSApp.dockTile.badgeLabel != label { NSApp.dockTile.badgeLabel = label }
    }

    private func notify(title: String, body: String, taskID: UUID, category: String? = nil) {
        guard canNotify, settings.notifications else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = category ?? notificationCategory(for: taskID)
        content.userInfo = ["task": taskID.uuidString]
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
