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
    /// Something a subagent said or did, with the id of the tool call that started the subagent.
    indirect case nested(parent: String, StreamItem)
    /// The task is asking whether it may use a tool, and waiting for the answer.
    case approval(ApprovalRequest)
    /// A question asked earlier no longer needs an answer.
    case approvalWithdrawn(id: String)
}

enum StreamParser {
    static let maxToolText = 6000

    static func parse(_ line: Data) -> [StreamItem] {
        guard !line.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = obj["type"] as? String
        else { return [] }

        // A subagent's messages are told apart by the call that started it.
        if let parent = obj["parent_tool_use_id"] as? String, type == "assistant" || type == "user" {
            var own = obj
            own["parent_tool_use_id"] = nil
            guard let data = try? JSONSerialization.data(withJSONObject: own) else { return [] }
            return parse(data).compactMap { item -> StreamItem? in
                // Its conversation is its own: the size of it says nothing about the task's.
                if case .context = item { return nil }
                return .nested(parent: parent, item)
            }
        }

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
            if let usage = message["usage"] as? [String: Any] {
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
                        input: pretty(input),
                        path: input["file_path"] as? String ?? input["notebook_path"] as? String,
                        edits: edits(tool: name, input: input)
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

        case "control_request":
            guard let request = obj["request"] as? [String: Any], request["subtype"] as? String == "can_use_tool",
                  let id = obj["request_id"] as? String, let tool = request["tool_name"] as? String else { return [] }
            let input = request["input"] as? [String: Any] ?? [:]
            func json(_ value: Any?) -> String? {
                guard let value, JSONSerialization.isValidJSONObject(value),
                      let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
                return String(decoding: data, as: UTF8.self)
            }
            var summary = summarize(tool: tool, input: input)
            // For a command, the command itself is what is being approved, not its description.
            if tool == "Bash", let command = input["command"] as? String { summary = command }
            return [.approval(ApprovalRequest(
                id: id, tool: tool, summary: summary, reason: request["decision_reason"] as? String,
                input: json(input) ?? "{}", toolUseID: request["tool_use_id"] as? String,
                suggestions: json(request["permission_suggestions"])))]

        case "control_cancel_request":
            return (obj["request_id"] as? String).map { [.approvalWithdrawn(id: $0)] } ?? []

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
            case .sessionInit, .rateLimit, .context, .approval, .approvalWithdrawn:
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
            case .nested(let parent, let inner):
                // Filed under the call that started the subagent. If that call can't be found
                // (its line was cleared away, say), it is shown in the open rather than lost.
                if !file(inner, under: parent, in: &events) { ingest([inner], into: &events) }
            }
        }
    }

    /// Adds a subagent's item to the steps of the call that started it, however deep that call is.
    private static func file(_ item: StreamItem, under parent: String, in events: inout [TranscriptEvent]) -> Bool {
        for i in events.indices.reversed() {
            guard case .tool(var call) = events[i].kind else { continue }
            if call.toolUseID == parent {
                ingest([item], into: &call.steps)
                events[i].kind = .tool(call)
                return true
            }
            if !call.steps.isEmpty, file(item, under: parent, in: &call.steps) {
                events[i].kind = .tool(call)
                return true
            }
        }
        return false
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

    static let markers = ["OPTIMUS_COMPLETE", "OPTIMUS_BLOCKED"]

    /// What may sit around a signal without making it anything else: space, Markdown emphasis,
    /// quotes and a full stop.
    private static let markerWrapping = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "*`\"'."))

    /// True when the text gives the signal: on a line of its own, or as its very last word.
    /// A signal that is only mentioned in passing ("I documented OPTIMUS_COMPLETE in the README")
    /// is not one, which matters when the task is about Optimus itself.
    static func hasMarker(_ marker: String, in text: String) -> Bool {
        if text.split(whereSeparator: \.isNewline).contains(where: { $0.trimmingCharacters(in: markerWrapping) == marker }) {
            return true
        }
        return endsWithMarker(marker, text) != nil
    }

    /// Where a signal that closes the text begins, if it does close it and stands as a word.
    private static func endsWithMarker(_ marker: String, _ text: String) -> String.Index? {
        var end = text.endIndex
        while end > text.startIndex, let last = text[..<end].unicodeScalars.last, markerWrapping.contains(last) {
            end = text.index(before: end)
        }
        guard text[..<end].hasSuffix(marker) else { return nil }
        var start = text.index(end, offsetBy: -marker.count)
        if start > text.startIndex {
            guard let before = text[..<start].unicodeScalars.last, markerWrapping.contains(before) else { return nil }
        }
        // Take the wrapping in front of it along: "…done. **OPTIMUS_COMPLETE**" leaves "…done."
        while start > text.startIndex, let before = text[..<start].unicodeScalars.last,
              markerWrapping.subtracting(CharacterSet(charactersIn: ".")).contains(before) {
            start = text.index(before: start)
        }
        return start
    }

    /// Removes Optimus's own completion signals, which are plumbing rather than something to read.
    static func stripMarkers(_ text: String) -> String {
        var kept = text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { line in !markers.contains(line.trimmingCharacters(in: markerWrapping)) }
            .joined(separator: "\n")
        for marker in markers {
            if let start = endsWithMarker(marker, kept) { kept = String(kept[..<start]) }
        }
        return kept.trimmingCharacters(in: .whitespacesAndNewlines)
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

    static let truncationNote = "\n… (truncated)"

    private static func clip(_ s: String) -> String {
        s.count > maxToolText ? String(s.prefix(maxToolText)) + truncationNote : s
    }

    /// What an editing tool was asked to replace with what, or nil for any other tool.
    static func edits(tool: String, input: [String: Any]) -> [FileEdit]? {
        func edit(_ fields: [String: Any]) -> FileEdit? {
            guard let new = fields["new_string"] as? String else { return nil }
            return FileEdit(old: clip(fields["old_string"] as? String ?? ""), new: clip(new))
        }
        switch tool {
        case "Edit":
            return edit(input).map { [$0] }
        case "MultiEdit":
            let all = (input["edits"] as? [[String: Any]] ?? []).compactMap(edit)
            return all.isEmpty ? nil : all
        case "Write":
            return (input["content"] as? String).map { [FileEdit(old: "", new: clip($0))] }
        default:
            return nil
        }
    }

    /// The whole of a tool's result, read back from a run's log, for one too long to keep in
    /// the transcript. Nil if the log doesn't hold it.
    static func fullToolResult(_ toolUseID: String, inLog path: String) -> String? {
        guard !toolUseID.isEmpty, let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        var from = text.startIndex
        while let found = text.range(of: toolUseID, range: from..<text.endIndex) {
            let lineStart = text[..<found.lowerBound].lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
            let lineEnd = text[found.upperBound...].firstIndex(of: "\n") ?? text.endIndex
            if let object = try? JSONSerialization.jsonObject(with: Data(text[lineStart..<lineEnd].utf8)) as? [String: Any],
               object["type"] as? String == "user", let message = object["message"] as? [String: Any],
               let content = message["content"] as? [[String: Any]],
               let block = content.first(where: { $0["type"] as? String == "tool_result" && $0["tool_use_id"] as? String == toolUseID }) {
                return flatten(block["content"])
            }
            from = lineEnd
        }
        return nil
    }
}
