import Foundation

/// One meaningful item decoded from a line of `claude -p --output-format stream-json`.
enum StreamItem {
    case sessionInit(id: String, servers: [String])
    case text(String)
    case thinking(String)
    case toolUse(ToolCall)
    case toolResult(id: String, content: String, isError: Bool)
    case result(ResultInfo)
    case rateLimit(RateLimitInfo)
    /// How many tokens of conversation a request carried.
    case context(Int)
}

enum StreamParser {
    static let maxToolText = 6000

    static func parse(_ line: Data) -> [StreamItem] {
        guard !line.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = obj["type"] as? String
        else { return [] }

        switch type {
        case "system":
            if obj["subtype"] as? String == "init", let sid = obj["session_id"] as? String {
                let servers = (obj["mcp_servers"] as? [[String: Any]] ?? []).compactMap { server -> String? in
                    guard let name = server["name"] as? String,
                          ["connected", "pending"].contains(server["status"] as? String ?? "") else { return nil }
                    return ToolRule.serverKey(name)
                }
                return [.sessionInit(id: sid, servers: servers)]
            }
            return []

        case "assistant":
            guard let message = obj["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { return [] }
            var size: [StreamItem] = []
            // Requests made by subagents carry their own, separate conversations.
            if obj["parent_tool_use_id"] as? String == nil, let usage = message["usage"] as? [String: Any] {
                let tokens = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
                    .reduce(0) { $0 + ((usage[$1] as? NSNumber)?.intValue ?? 0) }
                if tokens > 0 { size = [.context(tokens)] }
            }
            return size + content.compactMap { block -> StreamItem? in
                switch block["type"] as? String {
                case "text":
                    guard let raw = block["text"] as? String else { return nil }
                    let t = stripMarkers(raw)
                    guard !t.isEmpty else { return nil }
                    return .text(t)
                case "thinking":
                    guard let t = block["thinking"] as? String, !t.isEmpty else { return nil }
                    return .thinking(t)
                case "tool_use":
                    let name = block["name"] as? String ?? "Tool"
                    let input = block["input"] as? [String: Any] ?? [:]
                    return .toolUse(ToolCall(
                        toolUseID: block["id"] as? String ?? UUID().uuidString,
                        name: name,
                        summary: summarize(tool: name, input: input),
                        input: pretty(input)
                    ))
                default:
                    return nil
                }
            }

        case "user":
            guard let message = obj["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { return [] }
            return content.compactMap { block in
                guard block["type"] as? String == "tool_result",
                      let id = block["tool_use_id"] as? String else { return nil }
                return .toolResult(
                    id: id,
                    content: clip(flatten(block["content"])),
                    isError: block["is_error"] as? Bool ?? false
                )
            }

        case "rate_limit_event":
            guard let info = obj["rate_limit_info"] as? [String: Any], let status = info["status"] as? String else { return [] }
            func date(_ key: String) -> Date? {
                (info[key] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            }
            return [.rateLimit(RateLimitInfo(
                status: status, type: info["rateLimitType"] as? String, resetsAt: date("resetsAt"),
                overageStatus: info["overageStatus"] as? String, overageInUse: info["overageInUse"] as? Bool,
                isUsingOverage: info["isUsingOverage"] as? Bool, seenAt: Date()))]

        case "result":
            let isError = obj["is_error"] as? Bool ?? false
            let text = obj["result"] as? String ?? (obj["subtype"] as? String ?? "")
            let added = (obj["model_usage_since_last_result"] as? [String: Any])?.values
                .compactMap { (($0 as? [String: Any])?["costUSD"] as? NSNumber)?.doubleValue }
            return [.result(ResultInfo(
                isError: isError,
                text: text,
                costUSD: (obj["total_cost_usd"] as? NSNumber)?.doubleValue ?? 0,
                addedCostUSD: added.map { $0.reduce(0, +) },
                turns: (obj["num_turns"] as? NSNumber)?.intValue ?? 0,
                durationMs: (obj["duration_ms"] as? NSNumber)?.doubleValue ?? 0,
                sessionID: obj["session_id"] as? String
            ))]

        default:
            return []
        }
    }

    /// Appends parsed items to a transcript, attaching tool results to their calls.
    static func ingest(_ items: [StreamItem], into events: inout [TranscriptEvent]) {
        for item in items {
            switch item {
            case .sessionInit, .rateLimit, .context:
                break
            case .text(let t):
                events.append(TranscriptEvent(kind: .assistantText(t)))
            case .thinking(let t):
                events.append(TranscriptEvent(kind: .thinking(t)))
            case .toolUse(let call):
                events.append(TranscriptEvent(kind: .tool(call)))
            case .toolResult(let id, let content, let isError):
                for i in events.indices.reversed() {
                    if case .tool(var call) = events[i].kind, call.toolUseID == id {
                        call.result = content
                        call.isError = isError
                        events[i].kind = .tool(call)
                        break
                    }
                }
            case .result(let info):
                events.append(TranscriptEvent(kind: .result(info)))
            }
        }
    }

    // MARK: - Formatting

    static func summarize(tool: String, input: [String: Any]) -> String {
        let preferred: [String]
        switch tool {
        case "Bash": preferred = ["description", "command"]
        case "Read", "Edit", "Write", "NotebookEdit": preferred = ["file_path", "notebook_path"]
        case "Grep", "Glob": preferred = ["pattern"]
        case "Task", "Agent": preferred = ["description", "prompt"]
        case "WebFetch": preferred = ["url"]
        case "WebSearch": preferred = ["query"]
        case "Skill": preferred = ["skill"]
        default: preferred = []
        }
        for key in preferred {
            if let v = input[key] as? String, !v.isEmpty { return oneLine(v) }
        }
        for key in input.keys.sorted() {
            if let v = input[key] as? String, !v.isEmpty { return oneLine(v) }
        }
        return ""
    }

    /// Removes Optimus's own completion signals, which are plumbing rather than something to read.
    static func stripMarkers(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { line in
                let t = line.trimmingCharacters(in: .whitespaces)
                return t != "OPTIMUS_COMPLETE" && t != "OPTIMUS_BLOCKED"
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func oneLine(_ s: String) -> String {
        let line = s.split(whereSeparator: \.isNewline).first.map(String.init) ?? s
        return line.count > 160 ? String(line.prefix(160)) + "…" : line
    }

    private static func pretty(_ input: [String: Any]) -> String {
        guard !input.isEmpty,
              let data = try? JSONSerialization.data(
                withJSONObject: input, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let s = String(data: data, encoding: .utf8) else { return "" }
        return clip(s)
    }

    private static func flatten(_ content: Any?) -> String {
        if let s = content as? String { return s }
        if let blocks = content as? [[String: Any]] {
            return blocks.map { block in
                if let t = block["text"] as? String { return t }
                return "[\(block["type"] as? String ?? "content")]"
            }.joined(separator: "\n")
        }
        return ""
    }

    private static func clip(_ s: String) -> String {
        s.count > maxToolText ? String(s.prefix(maxToolText)) + "\n… (truncated)" : s
    }
}
