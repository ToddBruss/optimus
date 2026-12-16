import Foundation

/// What Claude Code last said about the account's usage limits (it reports this during every run).
struct RateLimitInfo: Codable, Hashable {
    var status: String
    var type: String?
    var resetsAt: Date?
    var overageStatus: String?
    var overageInUse: Bool?
    var isUsingOverage: Bool?
    var seenAt: Date
}

/// The account's usage credits: the same figures as the bar in Claude Code's own /usage screen.
struct UsageCredits: Equatable {
    var used: Double
    var limit: Double
    var currency: String
    var fetchedAt: Date
    /// Percentages at which Claude Code itself starts warning.
    var warningAt = 75.0
    var criticalAt = 90.0
    var limitReached = false

    var remaining: Double { max(0, limit - used) }
    var percent: Double { limit > 0 ? min(100, used / limit * 100) : 0 }

    /// Credits run on a calendar-month cycle, so the next reset is the first of next month.
    var resetsOn: Date? {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        guard let start = utc.date(from: utc.dateComponents([.year, .month], from: Date())) else { return nil }
        return utc.date(byAdding: .month, value: 1, to: start)
    }

    func money(_ amount: Double) -> String {
        amount.formatted(.currency(code: currency).precision(.fractionLength(2)))
    }
}

struct AccountInfo {
    var plan: String?
    var signIn: String?
    var organization: String?
}

struct ModelTotals: Identifiable {
    var model: String
    var input = 0
    var output = 0
    var cacheRead = 0
    var cacheWrite = 0
    var cost = 0.0
    var id: String { model }
}

/// Fetches usage facts from Claude Code and from Optimus's own task logs. Everything here blocks,
/// so it is called off the main thread.
enum UsageService {
    static func run(_ executable: String, _ arguments: [String], input: String? = nil,
                    directory: URL, environment: [String: String]) -> String? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let stdin = Pipe()
        process.standardInput = stdin
        guard (try? process.run()) != nil else { return nil }
        if let input { stdin.fileHandleForWriting.write(Data(input.utf8)) }
        try? stdin.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }

    static func account(claude: String, directory: URL, environment: [String: String]) -> AccountInfo {
        guard let text = run(claude, ["auth", "status"], directory: directory, environment: environment),
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        else { return AccountInfo() }
        return AccountInfo(plan: object["subscriptionType"] as? String,
                           signIn: object["authMethod"] as? String,
                           organization: object["orgName"] as? String)
    }

    /// Claude Code's own `/usage` report. It costs nothing: no model is called.
    static func report(claude: String, directory: URL, environment: [String: String]) -> String? {
        guard let text = run(claude, ["-p", "--output-format", "json", "--no-session-persistence"],
                             input: "/usage", directory: directory, environment: environment),
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              object["is_error"] as? Bool != true,
              let result = object["result"] as? String, !result.isEmpty
        else { return nil }
        return result
    }

    /// Reads the usage-credit figures Claude Code keeps in its own settings file. Claude Code
    /// refreshes them whenever it is asked for /usage, so call `report` first for current numbers.
    static func credits() -> UsageCredits? {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cache = root["cachedUsageUtilization"] as? [String: Any],
              let utilization = cache["utilization"] as? [String: Any],
              let spend = utilization["spend"] as? [String: Any],
              spend["enabled"] as? Bool != false
        else { return nil }

        func amount(_ key: String) -> (Double, String)? {
            guard let money = spend[key] as? [String: Any],
                  let minor = (money["amount_minor"] as? NSNumber)?.doubleValue else { return nil }
            let exponent = (money["exponent"] as? NSNumber)?.doubleValue ?? 2
            return (minor / pow(10, exponent), money["currency"] as? String ?? "USD")
        }
        guard let used = amount("used"), let limit = amount("limit"), limit.0 > 0 else { return nil }

        let fetched = (cache["fetchedAtMs"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } ?? Date()
        var credits = UsageCredits(used: used.0, limit: limit.0, currency: limit.1, fetchedAt: fetched)
        if let meter = utilization["meter"] as? [String: Any] {
            credits.warningAt = (meter["warning"] as? NSNumber)?.doubleValue ?? credits.warningAt
            credits.criticalAt = (meter["critical"] as? NSNumber)?.doubleValue ?? credits.criticalAt
        }
        if let extra = utilization["extra_usage"] as? [String: Any] {
            credits.limitReached = extra["spend_limit_reached"] as? Bool ?? false
        }
        return credits
    }

    /// Adds up tokens per model. Each inner list is one task's run logs, oldest first.
    ///
    /// A resumed session reports running totals, so each run counts only what it added to
    /// the run before it. A total that goes down means the session started over.
    static func modelTotals(logsByTask: [[String]]) -> [ModelTotals] {
        var totals: [String: ModelTotals] = [:]
        let marker = Data("\"type\":\"result\"".utf8)
        for logPaths in logsByTask {
            var previous: [String: ModelTotals] = [:]
            for path in logPaths {
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { continue }
                var usage: [String: Any]?
                for line in data.split(separator: 0x0A).reversed() where line.range(of: marker) != nil {
                    if let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                       let found = object["modelUsage"] as? [String: Any] {
                        usage = found
                        break
                    }
                }
                for (model, value) in usage ?? [:] {
                    guard let fields = value as? [String: Any] else { continue }
                    func int(_ key: String) -> Int { (fields[key] as? NSNumber)?.intValue ?? 0 }
                    var now = ModelTotals(model: model)
                    now.input = int("inputTokens")
                    now.output = int("outputTokens")
                    now.cacheRead = int("cacheReadInputTokens")
                    now.cacheWrite = int("cacheCreationInputTokens")
                    now.cost = (fields["costUSD"] as? NSNumber)?.doubleValue ?? 0
                    var base = previous[model] ?? ModelTotals(model: model)
                    if now.cost < base.cost || now.output < base.output || now.cacheRead < base.cacheRead {
                        base = ModelTotals(model: model)
                    }
                    var entry = totals[model] ?? ModelTotals(model: model)
                    entry.input += max(0, now.input - base.input)
                    entry.output += now.output - base.output
                    entry.cacheRead += now.cacheRead - base.cacheRead
                    entry.cacheWrite += max(0, now.cacheWrite - base.cacheWrite)
                    entry.cost += now.cost - base.cost
                    totals[model] = entry
                    previous[model] = now
                }
            }
        }
        return totals.values.sorted { $0.cost > $1.cost }
    }
}

func formatTokens(_ count: Int) -> String {
    switch count {
    case 1_000_000_000...: return String(format: "%.1fB", Double(count) / 1_000_000_000)
    case 1_000_000...: return String(format: "%.1fM", Double(count) / 1_000_000)
    case 1_000...: return String(format: "%.1fK", Double(count) / 1_000)
    default: return "\(count)"
    }
}
