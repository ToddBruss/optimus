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

    /// Adds up tokens per model across task runs. Each run's final result line carries the totals.
    static func modelTotals(logPaths: [String]) -> [ModelTotals] {
        var totals: [String: ModelTotals] = [:]
        let marker = Data("\"type\":\"result\"".utf8)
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
                var entry = totals[model] ?? ModelTotals(model: model)
                entry.input += int("inputTokens")
                entry.output += int("outputTokens")
                entry.cacheRead += int("cacheReadInputTokens")
                entry.cacheWrite += int("cacheCreationInputTokens")
                entry.cost += (fields["costUSD"] as? NSNumber)?.doubleValue ?? 0
                totals[model] = entry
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
