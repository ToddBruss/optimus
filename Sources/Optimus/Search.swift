import Foundation

/// A task that matches a search, and the words around the match.
struct SearchHit: Identifiable, Equatable {
    /// The task's id: a task is listed once, at the first place it matches.
    var id: UUID
    /// Where the match is: "Title", "Your message", "Claude's reply"…
    var place: String
    var snippet: String
}

enum TaskSearch {
    /// The text around the first place `needle` occurs in `text`, on one line; nil if it doesn't.
    static func snippet(of needle: String, in text: String, before: Int = 40, after: Int = 110) -> String? {
        guard let found = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
        let start = text.index(found.lowerBound, offsetBy: -before, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(found.upperBound, offsetBy: after, limitedBy: text.endIndex) ?? text.endIndex
        let words = text[start..<end].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (start > text.startIndex ? "…" : "") + words + (end < text.endIndex ? "…" : "")
    }

    /// Looks through one run's log for the first thing Claude said or did that mentions `needle`.
    /// The log is Claude Code's raw output, so a match is only counted if it is in something the
    /// transcript shows, not in the bookkeeping around it.
    static func firstMatch(of needle: String, inLog path: String) -> (place: String, snippet: String)? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        var from = text.startIndex
        // Text inside the log is JSON-escaped, so a quote or newline in the search wouldn't be
        // found by looking at it raw. Such a search checks every line instead.
        let plain = !needle.contains(where: { "\"\\\n\t/".contains($0) }) && needle.allSatisfy(\.isASCII)
        while from < text.endIndex {
            let lineStart: String.Index
            if plain {
                guard let found = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive],
                                             range: from..<text.endIndex) else { return nil }
                lineStart = text[..<found.lowerBound].lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
            } else {
                lineStart = from
            }
            let lineEnd = text[lineStart...].firstIndex(of: "\n") ?? text.endIndex
            for parsed in StreamParser.parse(Data(text[lineStart..<lineEnd].utf8)) {
                // What a subagent said and did is in the transcript too, under its call.
                var item = parsed
                if case .nested(_, let inner) = parsed { item = inner }
                switch item {
                case .text(let said):
                    if let hit = snippet(of: needle, in: said) { return ("Claude's reply", hit) }
                case .toolUse(let call):
                    if let hit = snippet(of: needle, in: call.summary) ?? snippet(of: needle, in: call.input) {
                        return ("\(call.name) call", hit)
                    }
                case .toolResult(_, let content, _):
                    if let hit = snippet(of: needle, in: content) { return ("Tool result", hit) }
                default:
                    break
                }
            }
            from = lineEnd < text.endIndex ? text.index(after: lineEnd) : text.endIndex
        }
        return nil
    }
}

extension AppStore {
    /// Every task that mentions `query`, most recently active first: in its title, in what you
    /// asked, or in what Claude said and did. Archived tasks are included.
    func search(_ query: String) async -> [SearchHit] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard needle.count >= 2 else { return [] }
        let ordered = tasks.sorted { $0.updatedAt > $1.updatedAt }
        var hits: [UUID: SearchHit] = [:]
        var unread: [(id: UUID, logs: [String])] = []
        for task in ordered {
            // A run cleared from the task's history isn't shown, so it isn't searched.
            let runs = task.runs.filter { $0.cleared != true }
            let typed = runs.filter { !$0.auto }.map(\.prompt) + task.pendingPrompts.filter { !$0.auto }.map(\.text)
            if let hit = TaskSearch.snippet(of: needle, in: task.title) {
                hits[task.id] = SearchHit(id: task.id, place: "Title", snippet: hit)
            } else if let hit = typed.lazy.compactMap({ TaskSearch.snippet(of: needle, in: $0) }).first {
                hits[task.id] = SearchHit(id: task.id, place: "Your message", snippet: hit)
            } else {
                var seen = Set<String>()
                unread.append((task.id, runs.map(\.logPath).filter { seen.insert($0).inserted }))
            }
        }
        let fromLogs = await Task.detached(priority: .userInitiated) { () -> [SearchHit] in
            var found: [SearchHit] = []
            for entry in unread {
                if Task.isCancelled { break }
                // Newest run first: the latest mention is the likeliest one wanted.
                for path in entry.logs.reversed() {
                    if let match = TaskSearch.firstMatch(of: needle, inLog: path) {
                        found.append(SearchHit(id: entry.id, place: match.place, snippet: match.snippet))
                        break
                    }
                }
            }
            return found
        }.value
        for hit in fromLogs { hits[hit.id] = hit }
        return ordered.compactMap { hits[$0.id] }
    }

    func rename(_ id: UUID, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = tasks.firstIndex(where: { $0.id == id }), tasks[i].title != trimmed else { return }
        tasks[i].title = String(trimmed.prefix(200))
    }
}

extension AgentTask {
    /// A title for a task, taken from what it was asked: the first line that says something.
    /// A prompt may open with a rule of dashes or a blank line, which names nothing.
    static func title(for prompt: String) -> String {
        let lines = prompt.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let telling = lines.first { $0.contains(where: { $0.isLetter || $0.isNumber }) } ?? lines.first ?? ""
        return telling.isEmpty ? "Untitled task" : String(telling.prefix(70))
    }
}
