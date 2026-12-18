import XCTest
@testable import Optimus

/// Copies of a project for a task to work in, and what it changed there. These run real git
/// against repositories made in a temporary folder.
final class GitTests: XCTestCase {
    private var base = ""
    private var repo: String { base + "/repo" }

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("optimus-git-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: repo + "/sub dir", withIntermediateDirectories: true)
        try shell("git init -q -b main && git config user.email test@example.com && git config user.name Test"
            + " && printf 'one\\ntwo\\nthree\\nfour\\nfive\\nsix\\nseven\\neight\\n' > a.txt && printf 'keep\\n' > 'sub dir/b file.txt'"
            + " && echo 'ignored.log' > .gitignore && git add -A && git commit -qm first", in: repo)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: base)
    }

    private func shell(_ command: String, in directory: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, command)
    }

    private func read(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "<missing>" }
    private func status() -> String { Git.run(["status", "--porcelain"], in: repo).text }

    /// A copy of the repository as it is now, as a task would get.
    private func makeCopy() throws -> (root: String, base: String, branch: String) {
        let root = try XCTUnwrap(Git.location(of: repo)).root
        let snapshot = Git.snapshotCommit(of: root, message: "snapshot")
        let commit = try XCTUnwrap(snapshot.commit, snapshot.error ?? "")
        let copy = base + "/copies/one"
        XCTAssertNil(Git.addWorktree(repo: root, at: copy, branch: "optimus/test", from: commit))
        return (copy, commit, "optimus/test")
    }

    func testFindsTheRepositoryFromInsideIt() throws {
        let location = try XCTUnwrap(Git.location(of: repo + "/sub dir"))
        XCTAssertEqual(location.prefix, "sub dir/")
        XCTAssertTrue(location.root.hasSuffix("/repo"))
        XCTAssertNil(Git.location(of: NSTemporaryDirectory()))
    }

    func testACleanProjectIsCopiedFromItsOwnCommit() throws {
        let root = try XCTUnwrap(Git.location(of: repo)).root
        XCTAssertEqual(Git.snapshotCommit(of: root, message: "m").commit, Git.head(in: repo))
    }

    func testACopyHasUncommittedWorkButNotIgnoredFiles() throws {
        try shell("printf 'changed\\n' >> a.txt && echo new > untracked.txt && echo x > ignored.log && echo s > staged.txt && git add staged.txt", in: repo)
        let before = status()
        let copy = try makeCopy()
        XCTAssertEqual(status(), before, "taking the snapshot leaves the project and its index alone")
        XCTAssertNotEqual(copy.base, Git.head(in: repo))
        XCTAssertTrue(read(copy.root + "/a.txt").hasSuffix("changed\n"))
        XCTAssertEqual(read(copy.root + "/untracked.txt"), "new\n")
        XCTAssertEqual(read(copy.root + "/staged.txt"), "s\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.root + "/ignored.log"))
    }

    func testListsWhatChangedInACopy() throws {
        let copy = try makeCopy()
        try shell("printf 'ONE\\ntwo\\nthree\\nfour\\nfive\\nsix\\nseven\\neight\\n' > a.txt && echo made > created.txt"
            + " && git mv 'sub dir/b file.txt' 'sub dir/c file.txt' && printf '\\x00\\x01\\x02' > bin.dat", in: copy.root)
        let tree = try XCTUnwrap(Git.snapshotTree(of: copy.root))
        let changes = try XCTUnwrap(Git.changes(in: copy.root, from: copy.base, to: tree))
        XCTAssertEqual(changes.map(\.path), ["a.txt", "bin.dat", "created.txt", "sub dir/c file.txt"])
        XCTAssertEqual(changes.map(\.kind), [.modified, .added, .added, .renamed])
        XCTAssertEqual(changes[0].additions, 1)
        XCTAssertEqual(changes[0].deletions, 1)
        XCTAssertTrue(changes[0].lines.contains("+ONE") && changes[0].lines.contains("-one"))
        XCTAssertTrue(changes[1].binary)
        XCTAssertEqual(changes[3].oldPath, "sub dir/b file.txt")
        // Narrowed to the files a task edited.
        XCTAssertEqual(Git.changes(in: copy.root, from: copy.base, to: tree, paths: ["created.txt", "absent.txt"])?.map(\.path), ["created.txt"])
        XCTAssertEqual(Git.changes(in: copy.root, from: copy.base, to: tree, paths: []), [])
    }

    func testApplyingBringsTheChangesToTheProject() throws {
        let copy = try makeCopy()
        try shell("printf 'ONE\\ntwo\\nthree\\nfour\\nfive\\nsix\\nseven\\neight\\n' > a.txt && echo made > created.txt && chmod +x created.txt && rm 'sub dir/b file.txt'", in: copy.root)
        let tree = try XCTUnwrap(Git.snapshotTree(of: copy.root))
        XCTAssertEqual(Git.apply(from: copy.base, to: tree, in: repo), .clean)
        XCTAssertTrue(read(repo + "/a.txt").hasPrefix("ONE\n"))
        XCTAssertEqual(read(repo + "/created.txt"), "made\n")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: repo + "/created.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo + "/sub dir/b file.txt"))
        XCTAssertEqual(Git.run(["diff", "--cached", "--name-only"], in: repo).text, "", "nothing is staged")
        XCTAssertEqual(Git.apply(from: tree, to: tree, in: repo), .clean, "applying nothing changes nothing")
    }

    func testChangesElsewhereInTheSameFileAreMerged() throws {
        let copy = try makeCopy()
        try shell("printf 'ONE\\ntwo\\nthree\\nfour\\nfive\\nsix\\nseven\\neight\\n' > a.txt", in: copy.root)
        try shell("printf 'one\\ntwo\\nthree\\nfour\\nfive\\nsix\\nseven\\nEIGHT\\n' > a.txt", in: repo)
        let tree = try XCTUnwrap(Git.snapshotTree(of: copy.root))
        XCTAssertEqual(Git.apply(from: copy.base, to: tree, in: repo), .clean)
        XCTAssertEqual(read(repo + "/a.txt"), "ONE\ntwo\nthree\nfour\nfive\nsix\nseven\nEIGHT\n")
    }

    func testAConflictChangesNothingUnlessAsked() throws {
        let copy = try makeCopy()
        try shell("printf 'ONE\\ntwo\\nthree\\nfour\\nfive\\nsix\\nseven\\neight\\n' > a.txt && echo made > created.txt", in: copy.root)
        try shell("printf 'uno\\ntwo\\nthree\\nfour\\nfive\\nsix\\nseven\\neight\\n' > a.txt", in: repo)
        let tree = try XCTUnwrap(Git.snapshotTree(of: copy.root))
        XCTAssertEqual(Git.apply(from: copy.base, to: tree, in: repo), .conflicts(["a.txt"]))
        XCTAssertTrue(read(repo + "/a.txt").hasPrefix("uno\n"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo + "/created.txt"), "not even the files that didn't conflict")
        XCTAssertEqual(Git.apply(from: copy.base, to: tree, in: repo, markingConflicts: true), .conflicts(["a.txt"]))
        let merged = read(repo + "/a.txt")
        XCTAssertTrue(merged.contains("<<<<<<<") && merged.contains("uno") && merged.contains("ONE") && merged.contains(">>>>>>>"))
        XCTAssertEqual(read(repo + "/created.txt"), "made\n")
    }

    func testRemovingACopyKeepsABranchThatHasCommits() throws {
        let copy = try makeCopy()
        let root = try XCTUnwrap(Git.location(of: repo)).root
        Git.removeWorktree(repo: root, at: copy.root, branch: copy.branch, base: copy.base)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.root))
        XCTAssertEqual(Git.run(["branch", "--list", copy.branch], in: repo).text, "", "an untouched branch goes with its copy")

        let second = base + "/copies/two"
        XCTAssertNil(Git.addWorktree(repo: root, at: second, branch: "optimus/kept", from: copy.base))
        try shell("git config user.email test@example.com && git config user.name Test && echo work > w.txt && git add -A && git commit -qm work", in: second)
        Git.removeWorktree(repo: root, at: second, branch: "optimus/kept", base: copy.base)
        XCTAssertFalse(FileManager.default.fileExists(atPath: second))
        XCTAssertFalse(Git.run(["branch", "--list", "optimus/kept"], in: repo).text.isEmpty, "commits made in a copy are not thrown away")
    }
}
