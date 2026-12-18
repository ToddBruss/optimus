import Foundation

/// The little of git that Optimus needs: whether a folder is in a repository, a copy of it for
/// one task to work in, and what has changed since a known point.
///
/// Everything here runs git as a subprocess and waits for it, so call it off the main thread.
/// Nothing here touches a repository's index or checked-out files, except `addWorktree`,
/// `removeWorktree` and `apply`, which say so.
enum Git {
    /// What git is run with. The app sets this to the environment its tasks get.
    nonisolated(unsafe) static var environment = ProcessInfo.processInfo.environment

    struct Output {
        var status: Int32
        var out: Data
        var err: String
        var ok: Bool { status == 0 }
        var text: String { String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        /// What to tell the user when it failed.
        var complaint: String {
            let said = err.trimmingCharacters(in: .whitespacesAndNewlines)
            return said.isEmpty ? "git exited with status \(status)." : said
        }
    }

    @discardableResult
    static func run(_ arguments: [String], in directory: String, env extra: [String: String] = [:],
                    input: Data? = nil) -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        // Paths are reported as they are, not escaped, and nothing here may stop to ask a question.
        process.arguments = ["git", "-c", "core.quotepath=off"] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        var env = environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        // Looking at a repository shouldn't take a lock a task's own git command is waiting for.
        env["GIT_OPTIONAL_LOCKS"] = "0"
        for (key, value) in extra { env[key] = value }
        process.environment = env
        let out = Pipe(), err = Pipe(), stdin = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        do { try process.run() } catch {
            return Output(status: -1, out: Data(), err: error.localizedDescription)
        }
        // Both pipes are emptied as they fill, or a long answer would leave git waiting on us.
        let group = DispatchGroup()
        var errors = Data()
        group.enter()
        DispatchQueue.global().async {
            errors = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        if let input {
            group.enter()
            DispatchQueue.global().async {
                try? stdin.fileHandleForWriting.write(contentsOf: input)
                try? stdin.fileHandleForWriting.close()
                group.leave()
            }
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        group.wait()
        return Output(status: process.terminationStatus, out: data, err: String(decoding: errors, as: UTF8.self))
    }

    // MARK: - Repositories

    struct Location: Equatable {
        /// The top folder of the repository's checked-out files.
        var root: String
        /// Where the folder asked about sits inside it: "" at the top, else "sub/folder/".
        var prefix: String
    }

    /// The repository a folder is in, or nil if it isn't in one.
    static func location(of directory: String) -> Location? {
        let answer = run(["rev-parse", "--show-toplevel", "--show-prefix"], in: directory)
        guard answer.ok else { return nil }
        let lines = String(decoding: answer.out, as: UTF8.self).components(separatedBy: "\n")
        guard let root = lines.first, !root.isEmpty else { return nil }
        return Location(root: root, prefix: lines.count > 1 ? lines[1] : "")
    }

    /// The commit that is checked out, or nil in a repository with no commits yet.
    static func head(in directory: String) -> String? {
        let answer = run(["rev-parse", "--verify", "--quiet", "HEAD"], in: directory)
        return answer.ok && !answer.text.isEmpty ? answer.text : nil
    }

    static func exists(_ object: String, in directory: String) -> Bool {
        run(["cat-file", "-e", object], in: directory).ok
    }

    // MARK: - Snapshots

    /// A tree holding the repository's files as they are on disk right now: committed, changed
    /// and new ones, but not ignored ones. Built in an index of its own, so the real index and
    /// the files are left exactly as they were.
    static func snapshotTree(of root: String) -> String? {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("optimus-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        // Starting from a copy of the real index keeps what it knows about unchanged files, so
        // only files that really changed are read.
        let real = run(["rev-parse", "--git-path", "index"], in: root)
        if real.ok, !real.text.isEmpty {
            let path = real.text.hasPrefix("/") ? real.text : root + "/" + real.text
            try? FileManager.default.copyItem(atPath: path, toPath: scratch.path)
        }
        let env = ["GIT_INDEX_FILE": scratch.path]
        guard run(["add", "-A"], in: root, env: env).ok else { return nil }
        let tree = run(["write-tree"], in: root, env: env)
        return tree.ok && !tree.text.isEmpty ? tree.text : nil
    }

    /// A commit of the repository's files as they are now, for a copy to start from. With nothing
    /// uncommitted this is simply the commit already checked out. The commit made otherwise is on
    /// no branch until a copy is made from it.
    static func snapshotCommit(of root: String, message: String) -> (commit: String?, error: String?) {
        guard let tree = snapshotTree(of: root) else { return (nil, "Could not read the project's files.") }
        let head = head(in: root)
        if let head, run(["rev-parse", "\(head)^{tree}"], in: root).text == tree { return (head, nil) }
        let arguments = ["commit-tree", tree, "-m", message] + (head.map { ["-p", $0] } ?? [])
        var made = run(arguments, in: root)
        if !made.ok {
            // No name and email set up for git on this Mac: sign the snapshot as Optimus.
            let identity = ["GIT_AUTHOR_NAME": "Optimus", "GIT_AUTHOR_EMAIL": "optimus@localhost",
                            "GIT_COMMITTER_NAME": "Optimus", "GIT_COMMITTER_EMAIL": "optimus@localhost"]
            made = run(arguments, in: root, env: identity)
        }
        return made.ok && !made.text.isEmpty ? (made.text, nil) : (nil, made.complaint)
    }

    // MARK: - Worktrees

    /// Checks `commit` out into a new folder, on a new branch. Returns what went wrong, if anything.
    static func addWorktree(repo root: String, at path: String, branch: String, from commit: String) -> String? {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        let made = run(["worktree", "add", "-b", branch, path, commit], in: root)
        return made.ok ? nil : made.complaint
    }

    /// Removes a copy made by `addWorktree`, with whatever is in it. Its branch goes too unless
    /// commits were made on it, which are kept for the user to find.
    static func removeWorktree(repo root: String, at path: String, branch: String, base: String) {
        run(["worktree", "remove", "--force", path], in: root)
        try? FileManager.default.removeItem(atPath: path)
        run(["worktree", "prune"], in: root)
        if run(["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"], in: root).text == base {
            run(["branch", "-D", branch], in: root)
        }
    }

    /// A branch name git will accept, made from a task's title.
    static func branchName(for title: String, suffix: String) -> String {
        var slug = ""
        for scalar in title.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar), scalar.isASCII {
                slug.unicodeScalars.append(scalar)
            } else if !slug.hasSuffix("-") && !slug.isEmpty {
                slug += "-"
            }
            if slug.count >= 40 { break }
        }
        while slug.hasSuffix("-") { slug.removeLast() }
        return "optimus/" + (slug.isEmpty ? "task" : slug) + "-" + suffix
    }

    // MARK: - Changes

    struct FileChange: Identifiable, Equatable {
        enum Kind: String { case added = "A", modified = "M", deleted = "D", renamed = "R" }

        var path: String
        /// Where the file was before, if it was renamed.
        var oldPath: String?
        var kind: Kind
        var additions = 0
        var deletions = 0
        var binary = false
        /// The file's part of the diff, from its first hunk on.
        var lines: [String] = []
        /// True when the diff was too long to keep whole.
        var truncated = false

        var id: String { path }
    }

    static let maxLinesPerFile = 1500

    /// What differs between two points, each a commit or a tree. `paths` (relative to the
    /// repository's top folder) narrows it to those files. Nil if git couldn't say.
    static func changes(in root: String, from base: String, to tree: String, paths: [String]? = nil) -> [FileChange]? {
        let limit = paths.map { ["--"] + $0 } ?? []
        if let paths, paths.isEmpty { return [] }
        let names = run(["diff", "--name-status", "-z", "-M", base, tree] + limit, in: root)
        guard names.ok else { return nil }
        var files: [FileChange] = []
        var fields = names.out.split(separator: 0, omittingEmptySubsequences: true)
            .map { String(decoding: $0, as: UTF8.self) }[...]
        while let status = fields.popFirst(), let first = fields.popFirst() {
            switch status.first {
            case "R", "C":
                guard let second = fields.popFirst() else { break }
                files.append(FileChange(path: second, oldPath: status.first == "R" ? first : nil,
                                        kind: status.first == "R" ? .renamed : .added))
            case "A": files.append(FileChange(path: first, kind: .added))
            case "D": files.append(FileChange(path: first, kind: .deleted))
            default: files.append(FileChange(path: first, kind: .modified))
            }
        }
        guard !files.isEmpty else { return [] }

        let diff = run(["diff", "--no-color", "--no-ext-diff", "-M", base, tree] + limit, in: root)
        guard diff.ok else { return nil }
        // One section per file, in the order the names came in.
        var sections: [[Substring]] = []
        for line in String(decoding: diff.out, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("diff --git ") { sections.append([]) } else if !sections.isEmpty {
                sections[sections.count - 1].append(line)
            }
        }
        guard sections.count == files.count else { return files }
        for (index, section) in sections.enumerated() {
            var body = false
            for line in section {
                if !body {
                    if line.hasPrefix("@@") { body = true } else {
                        if line.hasPrefix("Binary files ") || line.hasPrefix("GIT binary patch") { files[index].binary = true }
                        continue
                    }
                }
                if line.hasPrefix("+") { files[index].additions += 1 }
                if line.hasPrefix("-") { files[index].deletions += 1 }
                if files[index].lines.count < maxLinesPerFile {
                    files[index].lines.append(String(line))
                } else {
                    files[index].truncated = true
                }
            }
            // The split leaves an empty last line after the file's final newline.
            if files[index].lines.last == "" { files[index].lines.removeLast() }
        }
        return files
    }

    enum Applied: Equatable {
        case clean
        /// These files were changed in the same places on both sides. With `markingConflicts`
        /// they now hold both versions, marked; without, nothing was changed.
        case conflicts([String])
        /// Nothing was changed.
        case failed(String)
    }

    /// Repeats the change from `base` to `tree` on the files in `root`, as they are on disk now.
    /// Where those files have moved on since `base`, the two sets of changes are merged the way
    /// git merges branches. The index is not touched, so new files arrive untracked.
    static func apply(from base: String, to tree: String, in root: String, markingConflicts: Bool = false) -> Applied {
        guard let ours = snapshotTree(of: root) else { return .failed("Could not read the project's files.") }
        let merge = run(["merge-tree", "--write-tree", "--name-only", "--merge-base=\(base)", ours, tree], in: root)
        var lines = String(decoding: merge.out, as: UTF8.self).components(separatedBy: "\n")[...]
        // Status 1 means a merge with conflicts; anything else that isn't 0 is a failure to merge at all.
        guard merge.status == 0 || merge.status == 1, let merged = lines.popFirst(), !merged.isEmpty else {
            return .failed(merge.complaint)
        }
        // After the tree come the conflicted files, up to an empty line.
        let conflicted = Array(lines.prefix { !$0.isEmpty })
        if merge.status == 1, !markingConflicts { return .conflicts(conflicted) }
        let diff = run(["diff", "--binary", "--full-index", "--no-color", "--no-ext-diff", ours, merged], in: root)
        guard diff.ok else { return .failed(diff.complaint) }
        if !diff.out.isEmpty {
            // From the files as they are to the merged result: this fits exactly.
            let done = run(["apply", "--whitespace=nowarn", "-"], in: root, input: diff.out)
            guard done.ok else { return .failed(done.complaint) }
        }
        return merge.status == 1 ? .conflicts(conflicted) : .clean
    }
}
