import Foundation

/// The file-based ways Claude Code can be programmed.
enum LibraryKind: String, CaseIterable, Identifiable, Hashable {
    case skill, agent, command

    var id: String { rawValue }

    var title: String {
        switch self {
        case .skill: return "Skills"
        case .agent: return "Subagents"
        case .command: return "Commands"
        }
    }

    var singular: String {
        switch self {
        case .skill: return "Skill"
        case .agent: return "Subagent"
        case .command: return "Command"
        }
    }

    var symbol: String {
        switch self {
        case .skill: return "wand.and.stars"
        case .agent: return "person.2.badge.gearshape"
        case .command: return "terminal"
        }
    }

    var folder: String {
        switch self {
        case .skill: return "skills"
        case .agent: return "agents"
        case .command: return "commands"
        }
    }

    var blurb: String {
        switch self {
        case .skill:
            return "Packaged instructions Claude loads on its own when a task matches the description, or when you type /name."
        case .agent:
            return "Specialised helpers with their own prompt and tool list that Claude can delegate work to."
        case .command:
            return "Reusable prompts you invoke by typing /name, with optional arguments."
        }
    }
}

enum LibraryScope: Hashable {
    case user
    case project(UUID)
}

struct LibraryItem: Identifiable, Hashable {
    var kind: LibraryKind
    var name: String
    var summary: String
    /// The markdown file to edit.
    var url: URL
    var id: String { url.path }
}

struct ConfigFile: Identifiable, Hashable {
    var title: String
    var detail: String
    var url: URL
    var starter: String
    var id: String { url.path }
    var isJSON: Bool { url.pathExtension == "json" }
    var exists: Bool { FileManager.default.fileExists(atPath: url.path) }
}

enum Library {
    static var userBase: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
    }

    static func list(_ kind: LibraryKind, base: URL) -> [LibraryItem] {
        let fm = FileManager.default
        let dir = base.appendingPathComponent(kind.folder)
        var items: [LibraryItem] = []

        switch kind {
        case .skill:
            // A skill is a folder holding SKILL.md. Folders without one (such as a synced
            // collection) are looked into one level further.
            var folders: [URL] = []
            for child in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
                if fm.fileExists(atPath: child.appendingPathComponent("SKILL.md").path) {
                    folders.append(child)
                } else {
                    folders += (try? fm.contentsOfDirectory(at: child, includingPropertiesForKeys: nil)) ?? []
                }
            }
            for child in folders {
                let file = child.appendingPathComponent("SKILL.md")
                guard fm.fileExists(atPath: file.path) else { continue }
                let meta = frontmatter(of: file)
                items.append(LibraryItem(
                    kind: kind,
                    name: meta["name"] ?? child.lastPathComponent,
                    summary: meta["description"] ?? "",
                    url: file))
            }
        case .agent, .command:
            guard let walker = fm.enumerator(at: dir, includingPropertiesForKeys: nil,
                                             options: [.skipsHiddenFiles]) else { break }
            let root = dir.standardizedFileURL.path
            for case let file as URL in walker where file.pathExtension == "md" {
                let meta = frontmatter(of: file)
                var relative = file.standardizedFileURL.deletingPathExtension().path
                if relative.hasPrefix(root + "/") { relative.removeFirst(root.count + 1) }
                let fallback = kind == .command ? relative.replacingOccurrences(of: "/", with: ":") : relative
                items.append(LibraryItem(
                    kind: kind,
                    name: kind == .agent ? (meta["name"] ?? fallback) : fallback,
                    summary: meta["description"] ?? "",
                    url: file))
            }
        }
        return items.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func targetURL(_ kind: LibraryKind, name: String, base: URL) -> URL {
        let dir = base.appendingPathComponent(kind.folder)
        switch kind {
        case .skill: return dir.appendingPathComponent(name).appendingPathComponent("SKILL.md")
        case .agent, .command: return dir.appendingPathComponent(name + ".md")
        }
    }

    @discardableResult
    static func create(_ kind: LibraryKind, name: String, description: String, base: URL) throws -> URL {
        let url = targetURL(kind, name: name, base: base)
        if FileManager.default.fileExists(atPath: url.path) {
            throw CocoaError(.fileWriteFileExists)
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try template(kind, name: name, description: description)
            .write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Moves the item to the Trash (a skill takes its whole folder with it).
    static func trash(_ item: LibraryItem) throws {
        let target = item.kind == .skill ? item.url.deletingLastPathComponent() : item.url
        try FileManager.default.trashItem(at: target, resultingItemURL: nil)
    }

    static func sanitize(name: String) -> String {
        let lowered = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let mapped = lowered.map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber)) ? ch : "-"
        }
        return String(mapped).split(separator: "-").joined(separator: "-")
    }

    static func template(_ kind: LibraryKind, name: String, description: String) -> String {
        let desc = description.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        let title = name.replacingOccurrences(of: "-", with: " ").capitalized
        switch kind {
        case .skill:
            return """
            ---
            name: \(name)
            description: \(desc.isEmpty ? "What this skill does and when Claude should use it." : desc)
            ---

            # \(title)

            ## When to use
            Describe the situations where this skill applies.

            ## Steps
            1. First step.
            2. Second step.

            ## Notes
            - Constraints, conventions, or things to double-check.

            """
        case .agent:
            return """
            ---
            name: \(name)
            description: \(desc.isEmpty ? "When Claude should delegate work to this subagent." : desc)
            tools: Read, Grep, Glob, Bash
            model: inherit
            ---

            You are \(title), a focused specialist.

            When invoked:
            1. Understand the request and gather the context you need.
            2. Do the work.
            3. Report back a short, concrete summary of what you found or changed.

            """
        case .command:
            return """
            ---
            description: \(desc.isEmpty ? "What this command does." : desc)
            argument-hint: [details]
            ---

            Write the prompt Claude should follow when this command runs.

            Arguments passed by the user: $ARGUMENTS

            """
        }
    }

    static func draftingPrompt(_ kind: LibraryKind, name: String, description: String, base: URL) -> String {
        let path = targetURL(kind, name: name, base: base).path
        let format: String
        switch kind {
        case .skill:
            format = "Use YAML frontmatter with `name` and `description` (the description must make clear when the skill should be used), followed by concise, actionable instructions. Put any supporting files in the same folder."
        case .agent:
            format = "Use YAML frontmatter with `name`, `description` (when to delegate to it) and a minimal `tools` list, followed by the subagent's system prompt."
        case .command:
            format = "Use YAML frontmatter with `description` and `argument-hint`, followed by the prompt. Reference user input with $ARGUMENTS."
        }
        return """
        Create a Claude Code \(kind.singular.lowercased()) named `\(name)` at `\(path)`.

        What it should do: \(description)

        \(format) Look at the surrounding project first so it fits how things are really done here. Only create or edit files for this \(kind.singular.lowercased()); when you are done, summarise what you wrote.
        """
    }

    static func configFiles(scope: LibraryScope, projectPath: String?) -> [ConfigFile] {
        switch scope {
        case .user:
            return [
                ConfigFile(title: "CLAUDE.md", detail: "Instructions for every project",
                           url: userBase.appendingPathComponent("CLAUDE.md"),
                           starter: "# My preferences\n\n- \n"),
                ConfigFile(title: "settings.json", detail: "Hooks, permissions, environment",
                           url: userBase.appendingPathComponent("settings.json"),
                           starter: settingsStarter),
            ]
        case .project:
            guard let projectPath else { return [] }
            let root = URL(fileURLWithPath: projectPath)
            return [
                ConfigFile(title: "CLAUDE.md", detail: "Project instructions",
                           url: root.appendingPathComponent("CLAUDE.md"),
                           starter: "# Project notes\n\n## Commands\n\n## Conventions\n"),
                ConfigFile(title: "settings.json", detail: "Shared hooks and permissions",
                           url: root.appendingPathComponent(".claude/settings.json"),
                           starter: settingsStarter),
                ConfigFile(title: "settings.local.json", detail: "Your private overrides",
                           url: root.appendingPathComponent(".claude/settings.local.json"),
                           starter: settingsStarter),
                ConfigFile(title: ".mcp.json", detail: "MCP servers for this project",
                           url: root.appendingPathComponent(".mcp.json"),
                           starter: "{\n  \"mcpServers\": {}\n}\n"),
            ]
        }
    }

    private static let settingsStarter = """
    {
      "permissions": {
        "allow": [],
        "deny": []
      },
      "hooks": {}
    }

    """

    /// Minimal YAML frontmatter reader: top-level `key: value` pairs, including values written
    /// as an indented block (`description: >` followed by indented lines).
    static func frontmatter(of url: URL) -> [String: String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return [:] }
        var result: [String: String] = [:]
        var blockKey: String?
        for line in lines.dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" { break }
            let indented = line.first?.isWhitespace ?? false
            if indented {
                if let key = blockKey, !trimmed.isEmpty {
                    result[key] = [result[key] ?? "", trimmed].filter { !$0.isEmpty }.joined(separator: " ")
                }
                continue
            }
            blockKey = nil
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.isEmpty || [">", "|", ">-", "|-", ">+", "|+"].contains(value) {
                blockKey = key
                continue
            }
            if value.count >= 2, let f = value.first, f == value.last, f == "\"" || f == "'" {
                value = String(value.dropFirst().dropLast())
            }
            result[key] = value
        }
        return result
    }
}
