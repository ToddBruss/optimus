import CoreTransferable
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Projects

struct Project: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var path: String
    /// The built-in project that points at ~/.claude (global Claude Code configuration).
    var isGlobal = false
    var defaultPermissionMode: PermissionMode = .acceptEdits
    var defaultModel = ""
    /// Reasoning effort for new tasks; nil leaves it to Claude Code.
    var defaultEffort: String?
    /// Permission rules passed to every task here, e.g. "mcp__linear" or "mcp__linear__list_issues".
    /// Optional so state saved by earlier versions still loads.
    var allowedTools: [String]?
    /// MCP servers Claude Code reported as available the last time a task ran here.
    var knownServers: [String]?
    /// Whether new tasks are told what earlier tasks in this project did. nil means yes.
    var shareHistory: Bool?
    /// Whether new tasks here work in a copy of their own. nil means no.
    var isolateTasks: Bool?
    var createdAt = Date()

    var url: URL { URL(fileURLWithPath: path) }
    var displayPath: String { (path as NSString).abbreviatingWithTildeInPath }
}

enum PermissionMode: String, Codable, CaseIterable, Identifiable {
    case plan, acceptEdits, auto, dontAsk, bypassPermissions

    var id: String { rawValue }

    var label: String {
        switch self {
        case .plan: return "Plan only"
        case .acceptEdits: return "Accept edits"
        case .auto: return "Auto"
        case .dontAsk: return "Don't ask"
        case .bypassPermissions: return "Bypass permissions"
        }
    }

    var help: String {
        switch self {
        case .plan: return "Read-only: Claude investigates and proposes a plan without changing anything."
        case .acceptEdits: return "File edits in the project are approved automatically; anything else that would need a prompt is denied."
        case .auto: return "Claude Code's auto mode decides which actions are safe to run unattended."
        case .dontAsk: return "Only actions already allowed by your settings run; everything else is denied."
        case .bypassPermissions: return "Every action runs without checks. Only use in a sandbox you can throw away."
        }
    }
}

let modelChoices: [(id: String, label: String)] = [
    ("", "Default model"),
    ("fable", "Fable"),
    ("opus", "Opus"),
    ("sonnet", "Sonnet"),
    ("haiku", "Haiku"),
]

// MARK: - Tasks

enum TaskStatus: String, Codable {
    case queued, running, completed, failed, stopped, interrupted, blocked

    var isActive: Bool { self == .queued || self == .running }

    var label: String {
        switch self {
        case .queued: return "Queued"
        case .running: return "Running"
        case .completed: return "Done"
        case .failed: return "Failed"
        case .stopped: return "Stopped"
        case .interrupted: return "Interrupted"
        case .blocked: return "Needs you"
        }
    }

    var symbol: String {
        switch self {
        case .queued: return "clock"
        case .running: return "circle.dotted"
        case .completed: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .stopped: return "stop.circle.fill"
        case .interrupted: return "exclamationmark.triangle.fill"
        case .blocked: return "hand.raised.fill"
        }
    }

    var color: Color {
        switch self {
        case .queued: return .secondary
        case .running: return .blue
        case .completed: return .green
        case .failed: return .red
        case .stopped: return .gray
        case .interrupted: return .yellow
        case .blocked: return .orange
        }
    }
}

struct PendingPrompt: Codable, Hashable {
    var text: String
    /// True when Optimus generated the prompt itself (continuous mode).
    var auto = false
    /// Paths of images attached to the prompt.
    var images: [String]?
}

struct RunRecord: Codable, Hashable {
    var prompt: String
    var auto: Bool
    var logPath: String
    var startedAt: Date
    var endedAt: Date?
    /// What this run added. Claude Code reports a running total for the whole session.
    var costUSD: Double = 0
    /// The session's running total as this run reported it. Nil if the run reported none.
    var sessionCost: Double?
    /// True when the run began a new session rather than continuing the one before it.
    var newSession: Bool?
    /// True once the run has been cleared from the task's history. Its log and cost are kept.
    var cleared: Bool?
    /// Cleared while it was running: log bytes before this point stay out of the history.
    var clearedOffset: UInt64?
    /// Where this run's output starts and ends in its log, when one process wrote several
    /// runs to the same file. Nil means the start of the file, and its end.
    var logStart: UInt64?
    var logEnd: UInt64?
    /// The user stopped this run.
    var stopped: Bool?
    var turns: Int = 0
    var errorNote: String?
    var images: [String]?
}

/// A copy of the project that one task works in by itself: a git worktree, on a branch of its
/// own, kept in Optimus's folder. Nothing the task does there reaches the project until its
/// changes are applied.
struct TaskWorktree: Codable, Hashable {
    /// The repository the copy was made from.
    var repo: String
    /// The copy's top folder.
    var root: String
    /// Where the task runs inside the copy: the project's folder, mirrored.
    var directory: String
    var branch: String
    /// The commit the copy started from: the project as it was then, uncommitted changes included.
    var base: String
    /// The copy's state the last time its changes were applied to the project.
    var appliedTree: String?
    var appliedAt: Date?
}

/// Where a project stood when a task that works in it directly began, to compare against later.
struct TaskStart: Codable, Hashable {
    var repo: String
    /// The files as they were, uncommitted changes included. Git may discard this after a few
    /// weeks, since nothing else refers to it; `head` is the fallback.
    var tree: String
    var head: String?
}

struct AgentTask: Identifiable, Codable, Equatable {
    var id = UUID()
    var projectID: UUID
    var title: String
    var status: TaskStatus = .queued

    var continuous = false
    var maxIterations = 10
    var iteration = 0

    var permissionMode: PermissionMode = .acceptEdits
    var model = ""

    var sessionID: String?
    var pid: Int32?
    var runs: [RunRecord] = []
    var pendingPrompts: [PendingPrompt] = []

    var activity = ""
    var lastMessage = ""
    var unread = false
    var scheduleID: UUID?

    // Added after the first release; optional so older saved state still loads.
    /// What the task reported when it last finished a pass, kept as context for later tasks.
    var summary: String?
    /// Stop continuing once the task has cost this much.
    var budgetUSD: Double?
    /// Consecutive failed passes that were retried automatically.
    var retries: Int?
    /// When set, the task waits until this time before its next pass.
    var retryAt: Date?
    /// The wait is for the account's usage limit to reset, not a pause after an ordinary failure.
    var waitingOnLimit: Bool?
    /// How many times in a row the task has waited out the usage limit.
    var limitWaits: Int?
    /// Reasoning effort (low … max); nil leaves it to Claude Code.
    var effort: String?
    /// The last pass was cut off by ending its process, so the session holds a request that
    /// was never answered. The next message tells Claude not to pick it back up.
    var cutOff: Bool?
    /// How many tokens of conversation the last request carried. Every step re-reads this much.
    var contextTokens: Int?
    /// What the task's status goes back to once a history compaction has finished.
    var afterCompact: TaskStatus?
    /// When the task was moved to the Archive. Nil while it is still listed in its project.
    var archivedAt: Date?
    /// Asked to work in a copy of the project rather than in the project itself.
    var isolate: Bool?
    /// The copy it works in, once made.
    var worktree: TaskWorktree?
    /// Where the project stood when the task began, for a task that works in it directly.
    var start: TaskStart?
    var isArchived: Bool { archivedAt != nil }

    var createdAt = Date()
    var updatedAt = Date()
    var startedAt: Date?
    var finishedAt: Date?

    var costUSD: Double { runs.reduce(0) { $0 + $1.costUSD } }

    /// The part of a reported session total that is new since the runs before `index`.
    func costAdded(byRun index: Int, reporting total: Double) -> Double {
        var before = 0.0
        if runs[index].newSession != true {
            for run in runs[..<index].reversed() {
                if let cost = run.sessionCost { before = cost; break }
                if run.newSession == true { break }
            }
        }
        // A total below the earlier one also means the session started over.
        return total >= before ? total - before : total
    }

    /// Runs saved before session totals were understood hold the running total as their cost.
    @discardableResult
    mutating func repairRunCosts() -> Bool {
        var changed = false
        for index in runs.indices where runs[index].sessionCost == nil && runs[index].costUSD > 0 {
            let total = runs[index].costUSD
            runs[index].costUSD = costAdded(byRun: index, reporting: total)
            runs[index].sessionCost = total
            changed = true
        }
        return changed
    }
    var turns: Int { runs.reduce(0) { $0 + $1.turns } }
}

// MARK: - Schedules

struct Schedule: Identifiable, Codable, Hashable {
    var id = UUID()
    var projectID: UUID
    var name: String
    var prompt: String
    var intervalMinutes: Int = 60
    var enabled = true
    var continuous = false
    var lastRun: Date?
    var nextRun = Date()

    // Added later; optional so schedules saved before them still load.
    /// Set for a schedule that runs at a time of day rather than every so often: minutes after
    /// midnight, local time.
    var timeOfDay: Int?
    /// The days it runs on at that time, as Calendar numbers them (1 is Sunday). Nil or empty
    /// means every day.
    var weekdays: [Int]?
    /// What its tasks run with. A schedule keeps its own, so changing a setting on some other
    /// task in the project can't change what runs unattended.
    var permissionMode: PermissionMode?
    var model: String?
    var effort: String?
    /// For a continuous schedule: how many passes each run gets, and what it may spend.
    var maxIterations: Int?
    var budgetUSD: Double?
    /// Each run works in a copy of the project rather than in the project itself.
    var isolate: Bool?
    /// How many of its finished runs stay listed in the project; older ones are archived as
    /// new ones finish. Nil keeps them all.
    var keepRuns: Int?

    /// When the schedule is next due, counting from `date`.
    func next(after date: Date, calendar: Calendar = .current) -> Date {
        guard let timeOfDay else {
            return date.addingTimeInterval(Double(max(1, intervalMinutes)) * 60)
        }
        var wanted = DateComponents()
        wanted.hour = timeOfDay / 60
        wanted.minute = timeOfDay % 60
        wanted.second = 0
        let days = (weekdays ?? []).filter { (1...7).contains($0) }
        guard !days.isEmpty else {
            return calendar.nextDate(after: date, matching: wanted, matchingPolicy: .nextTime) ?? date.addingTimeInterval(86_400)
        }
        return days.compactMap { day -> Date? in
            var components = wanted
            components.weekday = day
            return calendar.nextDate(after: date, matching: components, matchingPolicy: .nextTime)
        }.min() ?? date.addingTimeInterval(86_400)
    }

    /// How often it runs, for a list: "every 2 hours", "weekdays at 9:00 AM".
    var cadence: String {
        guard let timeOfDay else { return formatInterval(minutes: intervalMinutes) }
        var components = DateComponents()
        components.hour = timeOfDay / 60
        components.minute = timeOfDay % 60
        let time = Calendar.current.date(from: components)?.formatted(date: .omitted, time: .shortened)
            ?? String(format: "%d:%02d", timeOfDay / 60, timeOfDay % 60)
        let days = Set((weekdays ?? []).filter { (1...7).contains($0) })
        let which: String
        switch days {
        case [], Set(1...7): which = "every day"
        case [2, 3, 4, 5, 6]: which = "weekdays"
        case [1, 7]: which = "weekends"
        default:
            let names = Calendar.current.shortWeekdaySymbols
            // In the order the week runs here, not always from Sunday.
            let first = Calendar.current.firstWeekday
            which = days.sorted { ($0 - first + 7) % 7 < ($1 - first + 7) % 7 }.map { names[$0 - 1] }.joined(separator: ", ")
        }
        return "\(which) at \(time)"
    }
}

// MARK: - Settings

struct AppSettings: Codable, Hashable {
    var claudePath = ""
    var maxConcurrent = 3
    var notifications = true
    /// The order the user dragged finished tasks into. Tasks not listed sit above, newest first.
    var recentOrder: [UUID]?
    /// Keep the Mac from idle-sleeping while a task is running. nil means no.
    var keepAwake: Bool?
    /// The most recent usage-limit status Claude Code reported during a task.
    var rateLimit: RateLimitInfo?
    /// Compact a task's history once it carries more than this many tokens. nil means the
    /// default; 0 turns it off.
    var compactAbove: Int?
    var compactLimit: Int { compactAbove ?? 150_000 }
    /// How many minutes a task waits for an answer when it asks to use something its permission
    /// mode doesn't cover. nil means the default; 0 means don't ask, refuse at once; a negative
    /// number means wait as long as it takes.
    var approvalWait: Int?
    var approvalMinutes: Int { approvalWait ?? 5 }
}

/// A running task asking whether it may use a tool: something its permission mode would have
/// stopped to ask a person about.
struct ApprovalRequest: Identifiable, Equatable {
    /// Claude Code's id for the question, which the answer quotes.
    var id: String
    var tool: String
    /// The command, file or description, on one line.
    var summary: String
    /// Why it needs asking, in Claude Code's words.
    var reason: String?
    /// The tool's input as JSON, handed back unchanged with a yes.
    var input: String
    var toolUseID: String?
    /// Rules Claude Code suggests would cover this in future, as JSON.
    var suggestions: String?
    var askedAt = Date()

    /// The MCP server the tool belongs to, if it is one.
    var server: String? { ToolRule.server(of: tool) }
}

/// Turns a Markdown reply into a plain one-line snippet for cards and lists.
func plainSnippet(_ text: String) -> String {
    var result = text
    for marker in ["**", "`", "~~"] { result = result.replacingOccurrences(of: marker, with: "") }
    let words = result.split(whereSeparator: \.isWhitespace).filter { word in
        !["-", "*", "+", "#", "##", "###", "####", "|", ">"].contains(String(word))
    }
    return words.joined(separator: " ")
}

struct PersistedState: Codable {
    var projects: [Project]
    var tasks: [AgentTask]
    var schedules: [Schedule]
    var settings: AppSettings
}

// MARK: - Transcript

/// One replacement an editing tool made: the text that was there and the text put in its place.
/// A file written whole has nothing for `old`.
struct FileEdit: Equatable {
    var old: String
    var new: String
}

struct ToolCall {
    var toolUseID: String
    var name: String
    var summary: String
    var input: String
    var result: String?
    var isError = false
    /// The file the call reads or writes, for the tools that work on one file.
    var path: String?
    /// What a subagent started by this call said and did.
    var steps: [TranscriptEvent] = []
    /// For an editing tool: what it replaced with what, to show as a change rather than as JSON.
    var edits: [FileEdit]?
    /// True when the result was too long to keep whole. The rest is still in the task's log.
    var resultTruncated: Bool { result?.hasSuffix(StreamParser.truncationNote) ?? false }

    /// True for a call that changed a file through one of Claude Code's editing tools.
    var editedFile: String? {
        guard !isError, ["Edit", "Write", "MultiEdit", "NotebookEdit"].contains(name) else { return nil }
        return path
    }

    /// The tool name, when this call was refused because nobody was there to approve it.
    var deniedTool: String? {
        guard isError, let result,
              let start = result.range(of: "Claude requested permissions to use "),
              let end = result.range(of: ", but you haven't granted it", range: start.upperBound..<result.endIndex)
        else { return nil }
        let tool = String(result[start.upperBound..<end.lowerBound])
        return tool.contains(" ") ? nil : tool
    }
}

extension ToolCall {
    /// True when the call was refused by a permission check rather than failing on its own.
    var isPermissionRefusal: Bool {
        guard isError, let result else { return false }
        if deniedTool != nil { return true }
        return ["requires approval", "Approve only if you trust", "can't be checked before it runs",
                "requested permissions"].contains { result.contains($0) }
    }
}

enum ToolRule {
    /// The form a server's name takes inside tool names: "claude.ai Claude Docs" -> "claude_ai_Claude_Docs".
    static func serverKey(_ name: String) -> String {
        String(name.map { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-") ? ch : "_"
        })
    }

    /// "mcp__linear__list_issues" -> "linear"; nil for built-in tools.
    static func server(of tool: String) -> String? {
        let parts = tool.components(separatedBy: "__")
        return parts.count >= 3 && parts[0] == "mcp" ? parts[1] : nil
    }

    static func isCovered(_ tool: String, by rules: [String]) -> Bool {
        if rules.contains(tool) { return true }
        if let server = server(of: tool) { return rules.contains("mcp__\(server)") }
        return false
    }

    static func label(_ rule: String) -> String {
        let parts = rule.components(separatedBy: "__")
        guard parts.count >= 2, parts[0] == "mcp" else { return rule }
        return parts.count == 2 ? "\(parts[1]) (all tools)" : "\(parts[1]): \(parts[2...].joined(separator: "__"))"
    }
}

struct ResultInfo {
    var isError: Bool
    var text: String
    /// The session's running total, across every pass so far.
    var costUSD: Double
    /// What this result alone cost, when Claude Code reports it.
    var addedCostUSD: Double?
    var turns: Int
    var durationMs: Double
    var sessionID: String?
}

struct TranscriptEvent: Identifiable {
    enum Kind {
        case userPrompt(String, auto: Bool)
        /// Images sent with the prompt just before this event.
        case attachments([String])
        case assistantText(String)
        case thinking(String)
        case tool(ToolCall)
        case result(ResultInfo)
        case error(String)
        case note(String)
    }

    let id = UUID()
    var kind: Kind
}

extension Array where Element == TranscriptEvent {
    /// Every tool call here, including the ones subagents made, in the order they happened.
    var toolCalls: [ToolCall] {
        flatMap { event -> [ToolCall] in
            guard case .tool(let call) = event.kind else { return [] }
            return [call] + call.steps.toolCalls
        }
    }
}

// MARK: - Navigation

enum SidebarItem: Hashable {
    case activity
    case usage
    case project(UUID)
    case library(LibraryKind)
    case config
    case schedules
    case archive
}

/// A task being dragged: from a task list onto Archive in the sidebar, or from the Archive back
/// onto its project. It carries a type of its own, so nothing else accepts it as text.
struct TaskDrag: Codable, Transferable {
    var id: UUID

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .optimusTask)
    }
}

extension UTType {
    /// Declared in Info.plist, which a drop depends on: without the declaration the system
    /// doesn't know the type holds data, and a dropped task arrives empty.
    static let optimusTask = UTType(exportedAs: "dev.optimus.task")
}

// MARK: - Helpers

func formatCost(_ usd: Double) -> String {
    usd < 0.005 ? "$0.00" : String(format: "$%.2f", usd)
}

/// A time for a sentence: just the time if it is today, the day as well if not.
func formatWhen(_ date: Date) -> String {
    date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
}

func formatInterval(minutes: Int) -> String {
    if minutes % 1440 == 0 { let d = minutes / 1440; return d == 1 ? "every day" : "every \(d) days" }
    if minutes % 60 == 0 { let h = minutes / 60; return h == 1 ? "every hour" : "every \(h) hours" }
    return minutes == 1 ? "every minute" : "every \(minutes) minutes"
}

func shellQuote(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// The reasoning effort levels Claude Code accepts. Lower is quicker and cheaper.
enum Effort {
    static let choices: [(id: String, label: String)] = [
        ("", "Default"), ("low", "Low"), ("medium", "Medium"), ("high", "High"), ("xhigh", "Extra high"), ("max", "Max"),
    ]
    static func label(_ id: String?) -> String { choices.first { $0.id == (id ?? "") }?.label ?? (id ?? "Default") }
}

/// The choices last made for a task, kept in user defaults so they carry over to the next
/// task, project and launch without being set again.
enum Preferences {
    private static let defaults = UserDefaults.standard

    static var permissionMode: PermissionMode {
        get { defaults.string(forKey: "taskPermissionMode").flatMap(PermissionMode.init(rawValue:)) ?? .auto }
        set { defaults.set(newValue.rawValue, forKey: "taskPermissionMode") }
    }
    static var model: String {
        get { defaults.string(forKey: "taskModel") ?? "" }
        set { defaults.set(newValue, forKey: "taskModel") }
    }
    static var effort: String {
        get { defaults.string(forKey: "taskEffort") ?? "" }
        set { defaults.set(newValue, forKey: "taskEffort") }
    }
}
