import Foundation
import SwiftUI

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

struct AgentTask: Identifiable, Codable {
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
    /// Reasoning effort (low … max); nil leaves it to Claude Code.
    var effort: String?
    /// The last pass was cut off by ending its process, so the session holds a request that
    /// was never answered. The next message tells Claude not to pick it back up.
    var cutOff: Bool?
    /// How many tokens of conversation the last request carried. Every step re-reads this much.
    var contextTokens: Int?
    /// What the task's status goes back to once a history compaction has finished.
    var afterCompact: TaskStatus?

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

struct ToolCall {
    var toolUseID: String
    var name: String
    var summary: String
    var input: String
    var result: String?
    var isError = false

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

// MARK: - Navigation

enum SidebarItem: Hashable {
    case activity
    case usage
    case project(UUID)
    case library(LibraryKind)
    case config
    case schedules
}

// MARK: - Helpers

func formatCost(_ usd: Double) -> String {
    usd < 0.005 ? "$0.00" : String(format: "$%.2f", usd)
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
