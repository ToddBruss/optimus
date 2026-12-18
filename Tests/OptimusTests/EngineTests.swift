import XCTest
@testable import Optimus

/// The engine end to end: tasks are started for real, against a stand-in for Claude Code that
/// answers according to a word in what it is sent. Data lives in a temporary folder.
@MainActor
final class EngineTests: XCTestCase {
    private var store: AppStore { AppStore.shared }
    private var folder = ""
    private var project = UUID()

    private static let standIn = #"""
    #!/bin/bash
    # A stand-in for claude: reads messages as the real one does and answers by keyword.
    [[ "$*" == *"--input-format"* ]] || exit 0
    D="$(dirname "$0")"
    echo "$*" >> "$D/args.log"
    say() { echo "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"$1\"}]}}"; }
    result() { echo "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":$1,\"result\":\"$2\",\"session_id\":\"stand-in\",\"total_cost_usd\":$3,\"num_turns\":1}"; }
    once() { [ -f "$D/$1" ] && return 1; touch "$D/$1"; return 0; }
    passes=0
    cost=0
    # How to behave is set by a word in a message, and remembered for a process that picks the
    # session back up. A process starting afresh starts with no such word.
    mode=""
    [[ "$*" == *"--resume"* ]] && mode="$(cat "$D/mode" 2>/dev/null)"
    while IFS= read -r line; do
      case "$line" in *control_request*) continue ;; esac
      echo "$line" >> "$D/inputs.log"
      echo '{"type":"system","subtype":"init","session_id":"stand-in","mcp_servers":[]}'
      case "$line" in *MODE_*) mode="${line##*MODE_}"; mode="${mode%%[^A-Z]*}"; echo "$mode" > "$D/mode" ;; esac
      passes=$((passes + 1))
      cost=$((cost + 1))
      case "$mode" in
        THREE) if [ "$passes" -ge 3 ]; then say "Finished."; result false "Finished.\nOPTIMUS_COMPLETE" "0.0$cost"; else say "Working."; result false "Working." "0.0$cost"; fi ;;
        NEVER) say "Still going."; result false "Still going." "0.0$cost" ;;
        BLOCKED) say "I need a password."; result false "I need a password.\nOPTIMUS_BLOCKED" "0.0$cost" ;;
        MENTION) say "Notes."; result false "I documented the OPTIMUS_BLOCKED and OPTIMUS_COMPLETE markers in the README." "0.0$cost" ;;
        LIMITEARLY) if once early; then
            echo "{\"type\":\"rate_limit_event\",\"rate_limit_info\":{\"status\":\"rejected\",\"resetsAt\":$(( $(date +%s) + 2 )),\"rateLimitType\":\"five_hour\"}}"
            result true "You have hit your limit" 0; exit 1
          fi; say "All done."; result false "All done." "0.0$cost" ;;
        LIMITLATE) if once late; then
            say "Starting on it."
            echo "{\"type\":\"rate_limit_event\",\"rate_limit_info\":{\"status\":\"rejected\",\"resetsAt\":$(( $(date +%s) + 2 )),\"rateLimitType\":\"five_hour\"}}"
            result true "You have hit your limit" 0; exit 1
          fi; say "All done."; result false "All done." "0.0$cost" ;;
        LIMITLONG) if once long; then
            echo "{\"type\":\"rate_limit_event\",\"rate_limit_info\":{\"status\":\"rejected\",\"resetsAt\":$(( $(date +%s) + 7200 )),\"rateLimitType\":\"five_hour\"}}"
            result true "You have hit your limit" 0; exit 1
          fi; say "All done."; result false "All done." "0.0$cost" ;;
        BROKEN) result true "Something broke" 0; exit 1 ;;
        SLOW) say "Thinking it over."; sleep 30; result false "Done at last." "0.0$cost" ;;
        ASK) echo "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"q$passes\",\"name\":\"Bash\",\"input\":{\"command\":\"curl example.com\"}}]}}"
          if [[ "$*" == *"--permission-prompt-tool stdio"* ]]; then
            # Ask the host, as Claude Code does, and wait for its answer.
            echo "{\"type\":\"control_request\",\"request_id\":\"req-$passes\",\"request\":{\"subtype\":\"can_use_tool\",\"tool_name\":\"Bash\",\"input\":{\"command\":\"curl example.com\",\"description\":\"Fetch the page\"},\"decision_reason\":\"This command requires approval\",\"tool_use_id\":\"q$passes\",\"permission_suggestions\":[{\"type\":\"addRules\",\"rules\":[{\"toolName\":\"Bash\",\"ruleContent\":\"curl example.com\"}],\"behavior\":\"allow\",\"destination\":\"localSettings\"}]}}"
            IFS= read -r answer; echo "$answer" >> "$D/answers.log"
          else
            answer="refused unasked"
          fi
          case "$answer" in
            *'"allow"'*) echo "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"q$passes\",\"content\":\"<html>\"}]}}"; say "Fetched."; result false "Fetched." "0.0$cost" ;;
            *) echo "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"q$passes\",\"is_error\":true,\"content\":\"This command requires approval\"}]}}"; say "Refused."; result false "Refused." "0.0$cost" ;;
          esac ;;
        DENIED) if once denied; then
            echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"d1","name":"mcp__linear__list_issues","input":{}}]}}'
            echo "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"d1\",\"is_error\":true,\"content\":\"Claude requested permissions to use mcp__linear__list_issues, but you haven't granted it yet.\"}]}}"
            say "I couldn't list the issues."; result false "I couldn't list the issues." "0.0$cost"
          else say "Listed them."; result false "Listed them." "0.0$cost"; fi ;;
        WRITE) echo "made by the task" > made.txt; printf 'one\nTWO\n' > notes.txt
          echo "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"w$passes\",\"name\":\"Write\",\"input\":{\"file_path\":\"$PWD/made.txt\",\"content\":\"made by the task\"}}]}}"
          echo "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"e$passes\",\"name\":\"Edit\",\"input\":{\"file_path\":\"$PWD/notes.txt\",\"old_string\":\"two\",\"new_string\":\"TWO\"}}]}}"
          pwd > "$D/cwd"; say "Wrote them."; result false "Wrote them." "0.0$cost" ;;
        *) say "All done."; result false "All done." "0.0$cost" ;;
      esac
    done
    """#

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("optimus-engine-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder + "/project", withIntermediateDirectories: true)
        let script = folder + "/claude"
        // The here-document above is indented with the code; a script's first line can't be.
        let body = Self.standIn.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.hasPrefix("    ") ? String($0.dropFirst(4)) : String($0) }.joined(separator: "\n")
        try body.write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        XCTAssertTrue(AppStore.supportFolder.path.contains("optimus-tests-"), "tests must never run against real data")
        store.settings.claudePath = script
        store.settings.maxConcurrent = 6
        store.settings.approvalWait = nil
        AppStore.approvalWaitOverride = nil
        AppStore.limitMargin = 0.5
        project = store.addProject(at: URL(fileURLWithPath: folder + "/project"))
    }

    override func tearDown() async throws {
        for task in store.tasks where task.projectID == project { store.deleteTask(task.id) }
        store.schedules.removeAll { $0.projectID == project }
        store.removeProject(project)
        try? await Task.sleep(for: .milliseconds(200))
        try? FileManager.default.removeItem(atPath: folder)
    }

    // MARK: Helpers

    private func start(_ prompt: String, continuous: Bool = false, passes: Int = 10, budget: Double? = nil) -> UUID {
        store.createTask(projectID: project, prompt: prompt, continuous: continuous, maxIterations: passes,
                         permissionMode: .acceptEdits, model: "", budgetUSD: budget)
    }

    /// Waits for something the engine does on its own timers.
    private func wait(_ seconds: Double = 10, for what: String = "", until done: () -> Bool,
                      file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(done(), "timed out waiting for \(what)", file: file, line: line)
    }

    private func settled(_ id: UUID) -> Bool { store.task(id).map { !$0.status.isActive } ?? true }

    private func sent() -> [String] {
        let text = (try? String(contentsOfFile: folder + "/inputs.log", encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { line -> String? in
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let message = object["message"] as? [String: Any] else { return nil }
            if let text = message["content"] as? String { return text }
            return (message["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined()
        }
    }

    private func notes(_ id: UUID) -> [String] {
        (store.transcripts[id] ?? []).compactMap { if case .note(let text) = $0.kind { return text } else { return nil } }
    }

    // MARK: Passes

    func testASinglePassFinishes() async {
        let id = start("Say hello")
        await wait(for: "the task to finish") { settled(id) }
        let task = store.task(id)!
        XCTAssertEqual(task.status, .completed)
        XCTAssertEqual(task.summary, "All done.")
        XCTAssertEqual(task.runs.count, 1)
        XCTAssertEqual(task.costUSD, 0.01, accuracy: 0.0001)
        XCTAssertEqual(task.sessionID, "stand-in")
        XCTAssertEqual(sent(), ["Say hello"])
    }

    func testAFollowUpGoesToTheSameProcessAndIsChargedItsShare() async {
        let id = start("Say hello")
        await wait(for: "the first pass") { settled(id) }
        store.send("And again", to: id)
        await wait(for: "the follow-up") { settled(id) && store.task(id)?.runs.count == 2 }
        let task = store.task(id)!
        XCTAssertEqual(task.status, .completed)
        // The stand-in reports a running total of 0.01 then 0.02, as Claude Code does.
        XCTAssertEqual(task.runs.map(\.costUSD), [0.01, 0.01])
        XCTAssertEqual(task.runs[0].logPath, task.runs[1].logPath, "one process, one log")
        let launches = (try? String(contentsOfFile: folder + "/args.log", encoding: .utf8))?.split(separator: "\n").count
        XCTAssertEqual(launches, 1)
    }

    func testAContinuousTaskKeepsGoingUntilItSaysItIsDone() async {
        let id = start("MODE_THREE build the thing", continuous: true)
        await wait(for: "three passes") { settled(id) }
        let task = store.task(id)!
        XCTAssertEqual(task.status, .completed)
        XCTAssertEqual(task.runs.count, 3)
        XCTAssertEqual(task.runs.map(\.auto), [false, true, true])
        XCTAssertEqual(task.summary, "Finished.", "the marker is kept out of the summary")
    }

    func testAContinuousTaskPausesAtItsPassLimit() async {
        let id = start("MODE_NEVER keep at it", continuous: true, passes: 2)
        await wait(for: "the pass limit") { settled(id) }
        XCTAssertEqual(store.task(id)?.status, .blocked)
        XCTAssertEqual(store.task(id)?.runs.count, 2)
        XCTAssertTrue(notes(id).contains { $0.contains("Paused after 2 passes") })
    }

    func testAContinuousTaskPausesAtItsSpendLimit() async {
        let id = start("MODE_NEVER keep at it", continuous: true, passes: 50, budget: 0.02)
        await wait(for: "the spend limit") { settled(id) }
        XCTAssertEqual(store.task(id)?.status, .blocked)
        XCTAssertEqual(store.task(id)?.runs.count, 2)
        XCTAssertTrue(notes(id).contains { $0.contains("spend limit") })
    }

    func testATaskThatNeedsSomeoneIsMarkedSo() async {
        let id = start("MODE_BLOCKED log in", continuous: true)
        await wait(for: "the task to stop") { settled(id) }
        XCTAssertEqual(store.task(id)?.status, .blocked)
        XCTAssertEqual(store.task(id)?.runs.count, 1)
    }

    func testASignalOnlyMentionedDoesNotEndTheTask() async {
        // Every pass talks about the signals without giving one, as a task about Optimus might.
        let id = start("MODE_MENTION document the markers", continuous: true, passes: 2)
        await wait(for: "the pass limit") { settled(id) }
        XCTAssertEqual(store.task(id)?.runs.count, 2, "the first pass didn't count as blocked or complete")
        XCTAssertTrue(notes(id).contains { $0.contains("Paused after 2 passes") })
    }

    // MARK: Failures

    func testAnOrdinaryFailureEndsASinglePassTask() async {
        let id = start("MODE_BROKEN do it")
        await wait(for: "the failure") { settled(id) }
        XCTAssertEqual(store.task(id)?.status, .failed)
        XCTAssertNil(store.task(id)?.retryAt)
    }

    func testAnOrdinaryFailureIsRetriedInAContinuousTask() async {
        let id = start("MODE_BROKEN do it", continuous: true)
        await wait(for: "the failure") { store.task(id)?.retryAt != nil }
        let task = store.task(id)!
        XCTAssertEqual(task.status, .queued)
        XCTAssertEqual(task.retries, 1)
        XCTAssertNotEqual(task.waitingOnLimit, true)
        XCTAssertEqual(task.retryAt!.timeIntervalSinceNow, 300, accuracy: 5)
        XCTAssertEqual(task.pendingPrompts.first?.text, AppStore.retryPrompt)
    }

    func testTheUsageLimitIsWaitedOutAndTheRequestSentAgain() async {
        let id = start("MODE_LIMITEARLY do the thing")
        await wait(for: "the limit") { store.task(id)?.waitingOnLimit == true }
        XCTAssertEqual(store.task(id)?.status, .queued)
        XCTAssertEqual(store.task(id)?.retries, nil, "the limit is not a strike against the task")
        XCTAssertTrue(notes(id).contains { $0.contains("usage limit") })
        await wait(for: "the reset") { settled(id) }
        XCTAssertEqual(store.task(id)?.status, .completed)
        XCTAssertNil(store.task(id)?.limitWaits)
        // Nothing had been done, so the same request went again.
        XCTAssertEqual(sent(), ["MODE_LIMITEARLY do the thing", "MODE_LIMITEARLY do the thing"])
    }

    func testAPassCutOffByTheLimitIsPickedBackUp() async {
        let id = start("MODE_LIMITLATE do the other thing")
        await wait(for: "the limit") { store.task(id)?.waitingOnLimit == true }
        await wait(for: "the reset") { settled(id) }
        XCTAssertEqual(store.task(id)?.status, .completed)
        XCTAssertEqual(sent(), ["MODE_LIMITLATE do the other thing", AppStore.retryPrompt])
    }

    func testAMessageEndsAWaitForTheLimit() async {
        let id = start("MODE_LIMITLONG wait")
        await wait(for: "the limit") { store.task(id)?.waitingOnLimit == true }
        XCTAssertEqual(store.task(id)!.retryAt!.timeIntervalSinceNow, 7200, accuracy: 10)
        store.send("try now", to: id)
        await wait(for: "it to run") { settled(id) }
        XCTAssertEqual(store.task(id)?.status, .completed)
        XCTAssertNotEqual(store.task(id)?.waitingOnLimit, true)
    }

    func testStoppingATaskLeavesItStopped() async {
        let id = start("MODE_SLOW take your time")
        await wait(for: "it to get going") { store.task(id)?.status == .running && store.task(id)?.lastMessage.isEmpty == false }
        store.stop(id)
        await wait(15, for: "it to stop") { settled(id) }
        XCTAssertEqual(store.task(id)?.status, .stopped)
        XCTAssertEqual(store.task(id)?.runs.last?.stopped, true)
        XCTAssertEqual(store.task(id)?.cutOff, true)
    }

    // MARK: A copy of the project, and what changed

    private var repo: String { folder + "/project" }

    private func makeRepository() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", "git init -q -b main && git config user.email t@example.com && git config user.name T && printf 'one\\ntwo\\n' > notes.txt && echo other > other.txt && git add -A && git commit -qm first && echo wip > wip.txt"]
        process.currentDirectoryURL = URL(fileURLWithPath: repo)
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func read(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "<missing>" }

    func testATaskInItsOwnCopyLeavesTheProjectAloneUntilApplied() async throws {
        try makeRepository()
        let id = store.createTask(projectID: project, prompt: "MODE_WRITE make the files", continuous: false,
                                  permissionMode: .acceptEdits, model: "", isolate: true)
        await wait(for: "the task to finish") { settled(id) }
        let task = store.task(id)!
        XCTAssertEqual(task.status, .completed)
        let copy = try XCTUnwrap(task.worktree)
        XCTAssertTrue(copy.root.hasPrefix(AppStore.supportFolder.path), "the copy is kept in Optimus's own folder")
        let ranIn = read(folder + "/cwd").trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(URL(fileURLWithPath: ranIn).resolvingSymlinksInPath().path,
                       URL(fileURLWithPath: copy.directory).resolvingSymlinksInPath().path, "the task ran in its copy")
        XCTAssertEqual(read(copy.root + "/wip.txt"), "wip\n", "the copy began with the project's uncommitted work")
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo + "/made.txt"), "the project is untouched")
        XCTAssertEqual(read(repo + "/notes.txt"), "one\ntwo\n")

        let changes = await store.changes(for: id)
        XCTAssertNil(changes.problem)
        XCTAssertEqual(changes.files.map(\.path), ["made.txt", "notes.txt"])
        XCTAssertEqual(changes.unapplied, 2)

        let applied = await store.applyChanges(of: id)
        XCTAssertEqual(applied, .applied)
        XCTAssertEqual(read(repo + "/made.txt"), "made by the task\n")
        XCTAssertEqual(read(repo + "/notes.txt"), "one\nTWO\n")
        let after = await store.changes(for: id)
        XCTAssertEqual(after.unapplied, 0)
        XCTAssertEqual(after.files.count, 2, "the task's changes are still listed once applied")
        XCTAssertNotNil(store.task(id)?.worktree?.appliedAt)

        store.deleteTask(id)
        await wait(for: "its copy and branch to be removed") {
            !FileManager.default.fileExists(atPath: copy.root) && Git.run(["branch", "--list", copy.branch], in: repo).text.isEmpty
        }
    }

    func testATaskInTheProjectItselfShowsTheFilesItEdited() async throws {
        try makeRepository()
        let id = start("MODE_WRITE make the files")
        await wait(for: "the task to finish") { settled(id) && store.task(id)?.start != nil }
        XCTAssertNil(store.task(id)?.worktree)
        XCTAssertEqual(store.editedFiles(for: id).map { ($0 as NSString).lastPathComponent }, ["made.txt", "notes.txt"])
        // Someone else changes another file meanwhile: it isn't this task's doing.
        try "changed by hand\n".write(toFile: repo + "/other.txt", atomically: true, encoding: .utf8)
        let changes = await store.changes(for: id)
        XCTAssertNil(changes.problem)
        XCTAssertEqual(changes.files.map(\.path), ["made.txt", "notes.txt"])
        XCTAssertEqual(changes.files.map(\.kind), [.added, .modified])
    }

    func testACopyCannotBeMadeOutsideARepository() async {
        let id = store.createTask(projectID: project, prompt: "anything", continuous: false,
                                  permissionMode: .acceptEdits, model: "", isolate: true)
        await wait(for: "it to fail") { settled(id) }
        XCTAssertEqual(store.task(id)?.status, .failed)
        XCTAssertTrue(store.task(id)?.lastMessage.contains("not in a git repository") == true)
        XCTAssertTrue(sent().isEmpty, "nothing was sent to Claude")
    }

    func testAQueuedMessageCanBeTakenBack() async {
        let id = start("MODE_SLOW take your time")
        await wait(for: "it to get going") { store.task(id)?.status == .running }
        store.send("first thought", to: id)
        store.send("second thought", to: id)
        XCTAssertEqual(store.task(id)?.pendingPrompts.map(\.text), ["first thought", "second thought"])
        XCTAssertEqual(store.cancelPending(at: 0, in: id)?.text, "first thought")
        XCTAssertEqual(store.task(id)?.pendingPrompts.map(\.text), ["second thought"])
        XCTAssertNil(store.cancelPending(at: 5, in: id), "nothing there to take back")
        XCTAssertEqual(store.task(id)?.status, .running, "the pass under way carries on")
        store.stop(id)
        await wait(15, for: "it to stop") { settled(id) }
        XCTAssertFalse(sent().contains("first thought"))
    }

    func testChangingTheModelStartsTheNextPassWithIt() async {
        let id = start("Say hello")
        await wait(for: "the first pass") { settled(id) }
        store.setModel("haiku", for: id)
        store.send("And again", to: id)
        await wait(for: "the follow-up") { settled(id) && store.task(id)?.runs.count == 2 }
        let launches = ((try? String(contentsOfFile: folder + "/args.log", encoding: .utf8)) ?? "").split(separator: "\n")
        XCTAssertEqual(launches.count, 2, "a different model needs a process of its own")
        XCTAssertFalse(launches[0].contains("--model"))
        XCTAssertTrue(launches[1].contains("--model haiku") && launches[1].contains("--resume stand-in"))
    }

    func testATaskCanBeToldToKeepGoingAfterItHasStarted() async {
        let id = start("MODE_THREE build the thing")
        await wait(for: "the first pass") { settled(id) }
        XCTAssertEqual(store.task(id)?.runs.count, 1, "one pass, and it stopped")
        store.setContinuous(true, passes: 10, budget: nil, for: id)
        store.send("carry on", to: id)
        await wait(for: "it to finish by itself") { settled(id) && store.task(id)?.status == .completed && (store.task(id)?.runs.count ?? 0) >= 3 }
        XCTAssertTrue(store.task(id)!.runs.contains { $0.auto }, "Optimus asked it to continue")
    }

    func testTurningOffKeepGoingEndsItAfterTheCurrentPass() async {
        let id = start("MODE_NEVER keep at it", continuous: true, passes: 50)
        await wait(for: "a couple of passes") { (store.task(id)?.runs.count ?? 0) >= 2 }
        store.setContinuous(false, passes: 50, budget: nil, for: id)
        await wait(for: "it to stop") { settled(id) }
        let runs = store.task(id)!.runs.count
        try? await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(store.task(id)?.runs.count, runs, "no further pass was started")
        XCTAssertFalse(store.task(id)!.status.isActive)
    }

    // MARK: Questions from a running task

    private func answers() -> [[String: Any]] {
        ((try? String(contentsOfFile: folder + "/answers.log", encoding: .utf8)) ?? "").split(separator: "\n").compactMap { line in
            let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            return (object?["response"] as? [String: Any])?["response"] as? [String: Any]
        }
    }

    func testATaskAsksAndIsAllowed() async {
        let id = start("MODE_ASK fetch the page")
        await wait(for: "the question") { store.approvals[id] != nil }
        let request = store.approvals[id]!
        XCTAssertEqual(request.tool, "Bash")
        XCTAssertEqual(request.summary, "curl example.com", "the command itself, not its description")
        XCTAssertEqual(request.reason, "This command requires approval")
        XCTAssertEqual(store.task(id)?.status, .running, "it waits rather than failing")
        XCTAssertEqual(store.attentionCount, 1)
        XCTAssertNotNil(store.approvalDeadline(for: id))

        store.answerApproval(id, allow: true)
        XCTAssertNil(store.approvals[id])
        await wait(for: "it to finish") { settled(id) }
        XCTAssertEqual(store.task(id)?.summary, "Fetched.")
        XCTAssertEqual(store.refusedCommandCount(for: id), 0)
        let answer = answers().first
        XCTAssertEqual(answer?["behavior"] as? String, "allow")
        XCTAssertEqual((answer?["updatedInput"] as? [String: Any])?["command"] as? String, "curl example.com", "the input goes back as it came")
        XCTAssertNil(answer?["updatedPermissions"])
        XCTAssertEqual(store.attentionCount, 0)
    }

    func testATaskAsksAndIsRefused() async {
        let id = start("MODE_ASK fetch the page")
        await wait(for: "the question") { store.approvals[id] != nil }
        store.handleNotification(action: AppStore.NotificationAction.deny, taskID: id, text: nil)
        await wait(for: "it to finish") { settled(id) }
        XCTAssertEqual(store.task(id)?.summary, "Refused.")
        XCTAssertEqual(answers().first?["behavior"] as? String, "deny")
        XCTAssertTrue((answers().first?["message"] as? String)?.contains("declined") == true)
    }

    func testAllowingForTheRestOfThePassKeepsTheRuleToTheSession() async {
        let id = start("MODE_ASK fetch the page")
        await wait(for: "the question") { store.approvals[id] != nil }
        store.answerApproval(id, allow: true, always: true)
        await wait(for: "it to finish") { settled(id) }
        let rules = answers().first?["updatedPermissions"] as? [[String: Any]]
        XCTAssertEqual(rules?.first?["destination"] as? String, "session", "not written into the project's settings")
        XCTAssertEqual(rules?.first?["type"] as? String, "addRules")
        XCTAssertNil(store.project(project)?.allowedTools, "a command is not an MCP tool to allow project-wide")
    }

    func testAnUnansweredQuestionIsRefusedAndLaterOnesAtOnce() async {
        AppStore.approvalWaitOverride = 1
        let id = start("MODE_ASK fetch the page", continuous: true, passes: 2)
        await wait(for: "the first question") { store.approvals[id] != nil }
        let asked = Date()
        await wait(for: "both passes") { settled(id) }
        XCTAssertGreaterThan(Date().timeIntervalSince(asked), 0.8, "the first question was given its time")
        XCTAssertLessThan(Date().timeIntervalSince(asked), 3.5, "the second was not waited on again")
        XCTAssertEqual(answers().count, 2)
        XCTAssertTrue(answers().allSatisfy { $0["behavior"] as? String == "deny" })
        XCTAssertTrue((answers().first?["message"] as? String)?.contains("requires approval") == true)
        XCTAssertEqual(store.refusedCommandCount(for: id), 1, "the task's page still offers to loosen its permissions")
        // Someone comes back to it: the next question is asked properly again.
        store.send("try once more", to: id)
        await wait(for: "the question to be asked again") { store.approvals[id] != nil }
        store.answerApproval(id, allow: true)
        await wait(for: "the pass") { (store.task(id)?.runs.count ?? 0) >= 3 && store.task(id)?.status != .running }
        store.stop(id)
    }

    func testQuestionsAreNotAskedWhenTurnedOffOrNeverNeeded() async {
        store.settings.approvalWait = 0
        let off = start("MODE_ASK fetch the page")
        await wait(for: "it to finish") { settled(off) }
        XCTAssertEqual(store.task(off)?.summary, "Refused.", "refused on the spot, as before")
        XCTAssertNil(store.approvals[off])
        store.settings.approvalWait = nil
        let bypass = store.createTask(projectID: project, prompt: "Say hello", continuous: false,
                                      permissionMode: .bypassPermissions, model: "")
        await wait(for: "it to finish") { settled(bypass) }
        // One line per launch, apart from the lines of anything long passed along with it.
        let launches = ((try? String(contentsOfFile: folder + "/args.log", encoding: .utf8)) ?? "").split(separator: "\n")
            .filter { $0.hasPrefix("-p ") }
        XCTAssertEqual(launches.count, 2)
        XCTAssertFalse(launches[0].contains("--permission-prompt-tool"))
        XCTAssertFalse(launches[1].contains("--permission-prompt-tool"), "a mode that never asks has nothing to ask")
    }

    func testStoppingATaskWithdrawsItsQuestion() async {
        let id = start("MODE_ASK fetch the page")
        await wait(for: "the question") { store.approvals[id] != nil }
        store.stop(id)
        XCTAssertNil(store.approvals[id])
        await wait(15, for: "it to stop") { settled(id) }
        XCTAssertEqual(store.task(id)?.status, .stopped)
    }

    // MARK: Acting from a notification

    func testANotificationOffersWhatWouldMoveTheTaskOn() async {
        let done = start("Say hello")
        let broken = start("MODE_BROKEN do it")
        await wait(for: "them to finish") { settled(done) && settled(broken) }
        XCTAssertEqual(store.notificationCategory(for: done), AppStore.NotificationAction.replyCategory)
        XCTAssertEqual(store.notificationCategory(for: broken), AppStore.NotificationAction.resumeCategory)

        store.handleNotification(action: AppStore.NotificationAction.reply, taskID: done, text: "  one more thing  ")
        await wait(for: "the reply to be answered") { settled(done) && store.task(done)?.runs.count == 2 }
        XCTAssertEqual(store.task(done)?.runs.last?.prompt, "one more thing")
        store.handleNotification(action: AppStore.NotificationAction.reply, taskID: done, text: "   ")
        XCTAssertEqual(store.task(done)?.runs.count, 2, "an empty reply sends nothing")

        store.handleNotification(action: AppStore.NotificationAction.resume, taskID: broken, text: nil)
        await wait(for: "the resumed pass") { settled(broken) && store.task(broken)?.runs.count == 2 }
        XCTAssertEqual(store.task(broken)?.runs.last?.prompt, "Continue where you left off.")
    }

    func testAllowingRefusedToolsFromANotification() async {
        let id = start("MODE_DENIED list the issues")
        await wait(for: "the pass that was refused") { settled(id) }
        XCTAssertEqual(store.blockedTools(for: id), ["mcp__linear__list_issues"])
        XCTAssertEqual(store.notificationCategory(for: id), AppStore.NotificationAction.allowCategory)
        store.handleNotification(action: AppStore.NotificationAction.allow, taskID: id, text: nil)
        XCTAssertEqual(store.project(project)?.allowedTools, ["mcp__linear__list_issues"], "just that tool, not its whole server")
        await wait(for: "the retry") { settled(id) && store.task(id)?.runs.count == 2 }
        XCTAssertEqual(store.task(id)?.summary, "Listed them.")
        XCTAssertTrue(store.blockedTools(for: id).isEmpty)
        let launches = ((try? String(contentsOfFile: folder + "/args.log", encoding: .utf8)) ?? "").split(separator: "\n")
        XCTAssertTrue(launches.last?.contains("--allowedTools mcp__linear__list_issues") == true)
    }

    // MARK: Schedules

    func testAScheduleRunsWithItsOwnSettings() async {
        store.rememberChoices(mode: .acceptEdits, model: "sonnet", effort: "high", in: project)
        var schedule = Schedule(projectID: project, name: "Nightly", prompt: "check things", enabled: false)
        schedule.permissionMode = .plan
        schedule.model = "haiku"
        schedule.effort = "low"
        schedule.continuous = true
        schedule.maxIterations = 3
        schedule.budgetUSD = 0.5
        store.schedules.append(schedule)
        // Someone picks Bypass for another task in the project.
        store.rememberChoices(mode: .bypassPermissions, model: "opus", effort: "max", in: project)
        store.runNow(schedule.id)
        let task = store.tasks.first { $0.scheduleID == schedule.id }!
        XCTAssertEqual(task.permissionMode, .plan)
        XCTAssertEqual(task.model, "haiku")
        XCTAssertEqual(task.effort, "low")
        XCTAssertEqual(task.maxIterations, 3)
        XCTAssertEqual(task.budgetUSD, 0.5)
        XCTAssertTrue(task.title.hasPrefix("Nightly · "))
        store.stop(task.id)
        await wait(15, for: "it to stop") { settled(task.id) }
    }

    // MARK: Putting tasks away, finding and naming them

    func testOnlyATaskAtRestCanBeArchived() async {
        let done = start("Say hello")
        await wait(for: "it to finish") { settled(done) }
        XCTAssertTrue(store.archive(done))
        XCTAssertTrue(store.tasks(for: project).isEmpty)
        XCTAssertEqual(store.archiveFolders.first { $0.project.id == project }?.tasks.map(\.id), [done])
        XCTAssertFalse(store.restore(done, to: UUID()), "a task can't be restored to some other project")
        store.alert = nil
        XCTAssertTrue(store.restore(done, to: project))
        XCTAssertEqual(store.tasks(for: project).map(\.id), [done])

        let busy = start("MODE_SLOW take your time")
        await wait(for: "it to get going") { store.task(busy)?.status == .running }
        XCTAssertFalse(store.archive(busy))
        store.alert = nil
        store.stop(busy)
        await wait(15, for: "it to stop") { settled(busy) }
    }

    func testArchivingFinishedTasksLeavesTheOnesThatNeedLookingAt() async {
        let done = start("Say hello")
        let another = start("Say hello again")
        let broken = start("MODE_BROKEN do it")
        await wait(for: "them to finish") { settled(done) && settled(another) && settled(broken) }
        XCTAssertEqual(store.archiveFinished(in: project), 2)
        XCTAssertEqual(store.tasks(for: project).map(\.id), [broken])
        XCTAssertEqual(store.archiveFinished(in: project), 0)
    }

    func testAScheduleCanTidyAwayItsOlderRuns() async {
        var schedule = Schedule(projectID: project, name: "Hourly", prompt: "check things", enabled: false)
        schedule.permissionMode = .acceptEdits
        schedule.keepRuns = 1
        store.schedules.append(schedule)
        var runs: [UUID] = []
        for _ in 0..<3 {
            store.runNow(schedule.id)
            let id = store.tasks.filter { $0.scheduleID == schedule.id }.max { $0.createdAt < $1.createdAt }!.id
            runs.append(id)
            await wait(for: "the run to finish") { settled(id) }
        }
        XCTAssertEqual(store.tasks(for: project).map(\.id), [runs[2]], "only the latest run is still listed")
        XCTAssertEqual(Set(store.tasks.filter(\.isArchived).map(\.id)).intersection(runs), Set(runs.prefix(2)))
    }

    // MARK: Keeping many tasks

    func testASaveEncodesOnlyWhatChanged() {
        var made: [UUID] = []
        for n in 0..<400 {
            var task = AgentTask(projectID: project, title: "Kept task \(n)")
            task.status = .completed
            task.archivedAt = Date()
            task.runs = [RunRecord(prompt: "prompt \(n)", auto: false, logPath: "/nonexistent/run.jsonl", startedAt: Date())]
            store.tasks.append(task)
            made.append(task.id)
        }
        store.saveNow()
        XCTAssertGreaterThanOrEqual(store.encodedInLastSave, 400)
        store.saveNow()
        XCTAssertEqual(store.encodedInLastSave, 0, "nothing changed, so nothing is encoded")
        store.rename(made[7], to: "Renamed")
        store.saveNow()
        XCTAssertEqual(store.encodedInLastSave, 1, "one task changed, one task encoded")
        for id in made { store.deleteTask(id) }
        store.saveNow()
    }

    func testATranscriptNobodyIsReadingIsLetGoAndReadBack() async {
        let id = start("Say hello")
        await wait(for: "it to finish") { settled(id) }
        let before = store.transcripts[id]?.count ?? 0
        XCTAssertGreaterThan(before, 1)
        store.selectedTaskID = id
        store.releaseIdleTranscripts(unusedFor: 0)
        XCTAssertNotNil(store.transcripts[id], "the task on screen keeps its transcript")
        store.selectedTaskID = nil
        store.releaseIdleTranscripts(unusedFor: 3600)
        XCTAssertNotNil(store.transcripts[id], "one used a moment ago is kept")
        store.releaseIdleTranscripts(unusedFor: 0)
        XCTAssertNil(store.transcripts[id])
        await store.loadTranscript(id)
        XCTAssertEqual(store.transcripts[id]?.count, before, "read back from the log, it is what it was")
        // Still usable by everything that reads it.
        XCTAssertEqual(store.refusedCommandCount(for: id), 0)
    }

    func testSearchFindsTitlesMessagesAndReplies() async {
        let id = start("Rename the frobnicator module")
        await wait(for: "it to finish") { settled(id) }
        let title = await store.search("FROBNICATOR")
        XCTAssertEqual(title.first { $0.id == id }?.place, "Title")
        store.rename(id, to: "Tidy up")
        XCTAssertEqual(store.task(id)?.title, "Tidy up")
        let message = await store.search("frobnicator")
        XCTAssertEqual(message.first { $0.id == id }?.place, "Your message")
        let reply = await store.search("all done")
        XCTAssertEqual(reply.first { $0.id == id }?.place, "Claude's reply")
        let nothing = await store.search("zebra-crossing")
        XCTAssertNil(nothing.first { $0.id == id })
        store.rename(id, to: "   ")
        XCTAssertEqual(store.task(id)?.title, "Tidy up", "a blank name is not a name")
    }
}
