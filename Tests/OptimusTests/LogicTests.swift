import XCTest
@testable import Optimus

/// The parts of Optimus that are plain functions of their inputs.
final class LogicTests: XCTestCase {
    private func line(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    // MARK: Reading Claude Code's output

    func testParsesTheStartOfASession() {
        let items = StreamParser.parse(line([
            "type": "system", "subtype": "init", "session_id": "abc",
            "mcp_servers": [["name": "claude.ai Docs", "status": "connected"], ["name": "broken", "status": "failed"]],
        ]))
        guard case .sessionInit(let id, let servers)? = items.first else { return XCTFail("no session") }
        XCTAssertEqual(id, "abc")
        XCTAssertEqual(servers, ["claude_ai_Docs"])
    }

    func testToolResultsAreAttachedToTheirCalls() {
        var events: [TranscriptEvent] = []
        StreamParser.ingest(StreamParser.parse(line(["type": "assistant", "message": ["content": [
            ["type": "text", "text": "Looking.\nOPTIMUS_COMPLETE"],
            ["type": "tool_use", "id": "t1", "name": "Edit", "input": ["file_path": "/tmp/a.swift", "old_string": "a", "new_string": "b"]],
        ]]])), into: &events)
        StreamParser.ingest(StreamParser.parse(line(["type": "user", "message": ["content": [
            ["type": "tool_result", "tool_use_id": "t1", "content": [["type": "text", "text": "done"]], "is_error": false],
        ]]])), into: &events)
        XCTAssertEqual(events.count, 2)
        guard case .assistantText(let text) = events[0].kind else { return XCTFail("no text") }
        XCTAssertEqual(text, "Looking.", "the completion marker is plumbing, not something to read")
        guard case .tool(let call) = events[1].kind else { return XCTFail("no tool call") }
        XCTAssertEqual(call.summary, "/tmp/a.swift")
        XCTAssertEqual(call.result, "done")
        XCTAssertEqual(call.editedFile, "/tmp/a.swift")
    }

    func testAFailedEditIsNotCountedAsAChange() {
        var call = ToolCall(toolUseID: "t", name: "Write", summary: "", input: "", path: "/tmp/x")
        XCTAssertEqual(call.editedFile, "/tmp/x")
        call.isError = true
        XCTAssertNil(call.editedFile)
        XCTAssertNil(ToolCall(toolUseID: "t", name: "Read", summary: "", input: "", path: "/tmp/x").editedFile)
    }

    func testContextSizeIgnoresSubagents() {
        let usage: [String: Any] = ["input_tokens": 10, "cache_read_input_tokens": 200, "cache_creation_input_tokens": 30]
        let own = StreamParser.parse(line(["type": "assistant", "message": ["content": [], "usage": usage]]))
        guard case .context(let tokens)? = own.first else { return XCTFail("no context size") }
        XCTAssertEqual(tokens, 240)
        let sub = StreamParser.parse(line(["type": "assistant", "parent_tool_use_id": "t9", "message": ["content": [], "usage": usage]]))
        XCTAssertTrue(sub.isEmpty)
    }

    func testASubagentsWorkIsFiledUnderTheCallThatStartedIt() {
        var events: [TranscriptEvent] = []
        func feed(_ object: [String: Any]) { StreamParser.ingest(StreamParser.parse(line(object)), into: &events) }
        func use(_ id: String, _ name: String, _ input: [String: Any], parent: String? = nil) {
            var object: [String: Any] = ["type": "assistant", "message": ["content": [["type": "tool_use", "id": id, "name": name, "input": input]]]]
            object["parent_tool_use_id"] = parent
            feed(object)
        }
        func result(_ id: String, _ text: String, parent: String? = nil, error: Bool = false) {
            var object: [String: Any] = ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": id, "content": text, "is_error": error]]]]
            object["parent_tool_use_id"] = parent
            feed(object)
        }
        feed(["type": "assistant", "message": ["content": [["type": "text", "text": "I'll have a subagent look."]]]])
        use("a1", "Agent", ["description": "Review the diff"])
        feed(["type": "assistant", "parent_tool_use_id": "a1", "message": ["content": [["type": "text", "text": "Reading the files."]]]])
        use("b1", "Edit", ["file_path": "/tmp/x.swift"], parent: "a1")
        result("b1", "edited", parent: "a1")
        // A subagent of the subagent.
        use("a2", "Agent", ["description": "Check one thing"], parent: "a1")
        use("c1", "Bash", ["command": "ls"], parent: "a2")
        result("c1", "Claude requested permissions to use Bash, but you haven't granted it yet.", parent: "a2", error: true)
        result("a2", "inner report", parent: "a1")
        result("a1", "outer report")
        feed(["type": "assistant", "message": ["content": [["type": "text", "text": "The subagent found nothing."]]]])

        XCTAssertEqual(events.count, 3, "the task's own transcript: two replies and one call")
        guard case .tool(let agent) = events[1].kind else { return XCTFail("no Agent call") }
        XCTAssertEqual(agent.result, "outer report")
        XCTAssertEqual(agent.steps.count, 3, "a reply, an edit and a subagent of its own")
        guard case .tool(let edit) = agent.steps[1].kind, case .tool(let inner) = agent.steps[2].kind else { return XCTFail("steps missing") }
        XCTAssertEqual(edit.result, "edited")
        XCTAssertEqual(inner.result, "inner report")
        XCTAssertEqual(inner.steps.count, 1)
        // Calls made by subagents still count: as edits, and as refusals to act on.
        XCTAssertEqual(events.toolCalls.map(\.name), ["Agent", "Edit", "Agent", "Bash"])
        XCTAssertEqual(events.toolCalls.compactMap(\.editedFile), ["/tmp/x.swift"])
        XCTAssertEqual(events.toolCalls.compactMap(\.deniedTool), ["Bash"])
    }

    func testASubagentWhoseCallIsMissingIsStillShown() {
        var events: [TranscriptEvent] = []
        StreamParser.ingest(StreamParser.parse(line(["type": "assistant", "parent_tool_use_id": "gone",
                                                     "message": ["content": [["type": "text", "text": "Orphaned."]]]])), into: &events)
        XCTAssertEqual(events.count, 1)
    }

    func testResultCarriesCostAndTurns() {
        let items = StreamParser.parse(line([
            "type": "result", "is_error": false, "result": "ok", "total_cost_usd": 1.5, "num_turns": 4, "session_id": "s",
            "model_usage_since_last_result": ["a": ["costUSD": 0.25], "b": ["costUSD": 0.5]],
        ]))
        guard case .result(let info)? = items.first else { return XCTFail("no result") }
        XCTAssertEqual(info.costUSD, 1.5)
        XCTAssertEqual(info.addedCostUSD, 0.75)
        XCTAssertEqual(info.turns, 4)
        XCTAssertFalse(info.isError)
    }

    func testJunkLinesAreIgnored() {
        XCTAssertTrue(StreamParser.parse(Data("not json".utf8)).isEmpty)
        XCTAssertTrue(StreamParser.parse(Data()).isEmpty)
        XCTAssertTrue(StreamParser.parse(line(["type": "something_new"])).isEmpty)
    }

    func testAPermissionQuestionIsRead() {
        let items = StreamParser.parse(line(["type": "control_request", "request_id": "r1", "request": [
            "subtype": "can_use_tool", "tool_name": "mcp__linear__create_issue", "tool_use_id": "t1",
            "input": ["title": "Bug"], "decision_reason": "Not allowed yet",
        ]]))
        guard case .approval(let request)? = items.first else { return XCTFail("no question") }
        XCTAssertEqual(request.id, "r1")
        XCTAssertEqual(request.server, "linear")
        XCTAssertEqual(request.input, "{\"title\":\"Bug\"}")
        XCTAssertNil(request.suggestions)
        // Other requests from Claude Code are not questions for the user.
        XCTAssertTrue(StreamParser.parse(line(["type": "control_request", "request_id": "r2", "request": ["subtype": "hook_callback"]])).isEmpty)
        guard case .approvalWithdrawn(let id)? = StreamParser.parse(line(["type": "control_cancel_request", "request_id": "r1"])).first else {
            return XCTFail("no withdrawal")
        }
        XCTAssertEqual(id, "r1")
        var events: [TranscriptEvent] = []
        StreamParser.ingest(items, into: &events)
        XCTAssertTrue(events.isEmpty, "the question isn't part of the transcript; the call and its result are")
    }

    // MARK: Edits and long results

    func testAnEditIsReadAsWhatItReplaced() {
        XCTAssertEqual(StreamParser.edits(tool: "Edit", input: ["file_path": "/a", "old_string": "x", "new_string": "y"]), [FileEdit(old: "x", new: "y")])
        XCTAssertEqual(StreamParser.edits(tool: "MultiEdit", input: ["edits": [["old_string": "a", "new_string": "b"], ["old_string": "c", "new_string": "d"]]])?.count, 2)
        XCTAssertEqual(StreamParser.edits(tool: "Write", input: ["file_path": "/a", "content": "whole file"]), [FileEdit(old: "", new: "whole file")])
        XCTAssertNil(StreamParser.edits(tool: "Bash", input: ["command": "ls"]))
        XCTAssertNil(StreamParser.edits(tool: "Edit", input: ["file_path": "/a"]))
    }

    func testAChangeKeepsTheLinesThatStayed() {
        XCTAssertEqual(DiffText.lines(old: "one\ntwo\nthree", new: "one\nTWO\nthree\nfour"),
                       [" one", "-two", "+TWO", " three", "+four"])
        XCTAssertEqual(DiffText.lines(old: "same", new: "same"), [" same"])
        XCTAssertEqual(DiffText.lines(old: "gone\nkept", new: "kept"), ["-gone", " kept"])
    }

    func testALongResultCanBeReadBackWhole() throws {
        let long = String(repeating: "0123456789", count: 2000)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("optimus-log-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let lines = [
            line(["type": "assistant", "message": ["content": [["type": "tool_use", "id": "toolu_long", "name": "Bash", "input": ["command": "cat big"]]]]]),
            line(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "toolu_long", "content": long]]]]),
        ]
        try Data(lines.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n").utf8).write(to: file)
        var events: [TranscriptEvent] = []
        for each in lines { StreamParser.ingest(StreamParser.parse(each), into: &events) }
        guard case .tool(let call) = events[0].kind else { return XCTFail("no call") }
        XCTAssertTrue(call.resultTruncated)
        XCTAssertLessThan(call.result!.count, long.count)
        XCTAssertEqual(StreamParser.fullToolResult("toolu_long", inLog: file.path), long)
        XCTAssertNil(StreamParser.fullToolResult("toolu_other", inLog: file.path))
    }

    // MARK: Completion signals

    func testASignalCountsOnItsOwnLineOrAsTheLastWord() {
        let done = "OPTIMUS_COMPLETE"
        XCTAssertTrue(StreamParser.hasMarker(done, in: "All tests pass.\nOPTIMUS_COMPLETE"))
        XCTAssertTrue(StreamParser.hasMarker(done, in: "All tests pass.\n\n**OPTIMUS_COMPLETE**\n"))
        XCTAssertTrue(StreamParser.hasMarker(done, in: "`OPTIMUS_COMPLETE`\nP.S. one more note"))
        XCTAssertTrue(StreamParser.hasMarker(done, in: "All tests pass. OPTIMUS_COMPLETE"))
        XCTAssertTrue(StreamParser.hasMarker(done, in: "OPTIMUS_COMPLETE"))
    }

    func testASignalMentionedInPassingIsNotOne() {
        let text = "I documented the OPTIMUS_BLOCKED and OPTIMUS_COMPLETE markers in the README."
        XCTAssertFalse(StreamParser.hasMarker("OPTIMUS_BLOCKED", in: text))
        XCTAssertFalse(StreamParser.hasMarker("OPTIMUS_COMPLETE", in: text))
        XCTAssertFalse(StreamParser.hasMarker("OPTIMUS_COMPLETE", in: "The constant is called NOT_OPTIMUS_COMPLETE"))
        XCTAssertFalse(StreamParser.hasMarker("OPTIMUS_COMPLETE", in: "Renamed OPTIMUS_COMPLETE to DONE\nand carried on."))
    }

    func testSignalsAreKeptOutOfWhatIsShown() {
        XCTAssertEqual(StreamParser.stripMarkers("All tests pass.\n**OPTIMUS_COMPLETE**"), "All tests pass.")
        XCTAssertEqual(StreamParser.stripMarkers("All tests pass. OPTIMUS_COMPLETE"), "All tests pass.")
        XCTAssertEqual(StreamParser.stripMarkers("Need a password.\n\nOPTIMUS_BLOCKED\n"), "Need a password.")
        let mention = "I documented the OPTIMUS_BLOCKED marker in the README."
        XCTAssertEqual(StreamParser.stripMarkers(mention), mention)
    }

    // MARK: Cost

    private func run(_ sessionCost: Double?, cost: Double = 0, newSession: Bool = false) -> RunRecord {
        var run = RunRecord(prompt: "p", auto: false, logPath: "", startedAt: Date())
        run.sessionCost = sessionCost
        run.costUSD = cost
        run.newSession = newSession ? true : nil
        return run
    }

    func testARunIsChargedOnlyWhatItAdded() {
        var task = AgentTask(projectID: UUID(), title: "t")
        task.runs = [run(1.0, newSession: true), run(nil), run(nil)]
        XCTAssertEqual(task.costAdded(byRun: 2, reporting: 1.75), 0.75, accuracy: 0.0001)
        // A new session starts its total again.
        task.runs = [run(1.0, newSession: true), run(nil, newSession: true)]
        XCTAssertEqual(task.costAdded(byRun: 1, reporting: 0.4), 0.4, accuracy: 0.0001)
        // So does a total lower than the one before it.
        task.runs = [run(2.0, newSession: true), run(nil)]
        XCTAssertEqual(task.costAdded(byRun: 1, reporting: 0.5), 0.5, accuracy: 0.0001)
    }

    func testOldRunningTotalsAreRepaired() {
        var task = AgentTask(projectID: UUID(), title: "t")
        task.runs = [run(nil, cost: 1.0, newSession: true), run(nil, cost: 1.5), run(nil, cost: 2.5)]
        XCTAssertTrue(task.repairRunCosts())
        XCTAssertEqual(task.runs.map(\.costUSD), [1.0, 0.5, 1.0])
        XCTAssertEqual(task.costUSD, 2.5, accuracy: 0.0001)
        XCTAssertFalse(task.repairRunCosts(), "a second repair finds nothing to do")
    }

    // MARK: Recalling prompts

    func testRecallStepsBackAndForthAndReturnsToTheDraft() {
        var recall = PromptRecall()
        var text = "half typed"
        let history = ["newest", "older", "oldest"]
        XCTAssertTrue(recall.step(older: true, text: &text, history: history))
        XCTAssertEqual(text, "newest")
        XCTAssertTrue(recall.step(older: true, text: &text, history: history))
        XCTAssertEqual(text, "older")
        XCTAssertTrue(recall.step(older: false, text: &text, history: history))
        XCTAssertEqual(text, "newest")
        XCTAssertTrue(recall.step(older: false, text: &text, history: history))
        XCTAssertEqual(text, "half typed")
        XCTAssertFalse(recall.step(older: false, text: &text, history: history), "nothing newer than the draft")
    }

    func testRecallLeavesArrowsAloneInMultiLineText() {
        var recall = PromptRecall()
        var text = "line one\nline two"
        XCTAssertFalse(recall.step(older: true, text: &text, history: ["earlier"]))
        XCTAssertEqual(text, "line one\nline two")
    }

    func testEditingARecalledPromptMakesItADraft() {
        var recall = PromptRecall()
        var text = ""
        let history = ["newest", "older"]
        _ = recall.step(older: true, text: &text, history: history)
        text = "newest, edited"
        XCTAssertFalse(recall.step(older: false, text: &text, history: history))
        XCTAssertEqual(text, "newest, edited")
    }

    // MARK: Tool rules

    func testToolRules() {
        XCTAssertEqual(ToolRule.server(of: "mcp__linear__list_issues"), "linear")
        XCTAssertNil(ToolRule.server(of: "Bash"))
        XCTAssertTrue(ToolRule.isCovered("mcp__linear__list_issues", by: ["mcp__linear"]))
        XCTAssertTrue(ToolRule.isCovered("Bash", by: ["Bash"]))
        XCTAssertFalse(ToolRule.isCovered("mcp__linear__list_issues", by: ["mcp__slack"]))
        XCTAssertEqual(ToolRule.label("mcp__linear"), "linear (all tools)")
        XCTAssertEqual(ToolRule.label("mcp__linear__list_issues"), "linear: list_issues")
        XCTAssertEqual(ToolRule.serverKey("claude.ai Claude Docs"), "claude_ai_Claude_Docs")
    }

    func testRecognisesARefusedTool() {
        var call = ToolCall(toolUseID: "t", name: "mcp__linear__list_issues", summary: "", input: "")
        call.isError = true
        call.result = "Claude requested permissions to use mcp__linear__list_issues, but you haven't granted it yet."
        XCTAssertEqual(call.deniedTool, "mcp__linear__list_issues")
        XCTAssertTrue(call.isPermissionRefusal)
        call.result = "command not found"
        XCTAssertNil(call.deniedTool)
        XCTAssertFalse(call.isPermissionRefusal)
    }

    // MARK: Usage limits

    func testWaitsForTheLimitToReset() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = now.addingTimeInterval(3 * 3600)
        let rejected = RateLimitInfo(status: "rejected", type: "five_hour", resetsAt: reset, seenAt: now)
        XCTAssertEqual(AppStore.limitReset(resultText: "whatever", limit: rejected, now: now),
                       reset.addingTimeInterval(AppStore.limitMargin))
        // The older message that ends in the reset time.
        XCTAssertEqual(AppStore.limitReset(resultText: "Claude AI usage limit reached|\(Int(reset.timeIntervalSince1970))", limit: nil, now: now),
                       reset.addingTimeInterval(AppStore.limitMargin))
        // A limit with no time given: look again in half an hour.
        XCTAssertEqual(AppStore.limitReset(resultText: "You've hit your limit", limit: nil, now: now), now.addingTimeInterval(1800))
        let stale = RateLimitInfo(status: "rejected", type: nil, resetsAt: now.addingTimeInterval(-60), seenAt: now)
        XCTAssertEqual(AppStore.limitReset(resultText: nil, limit: stale, now: now), now.addingTimeInterval(1800))
    }

    func testOtherFailuresAreNotTheLimit() {
        let now = Date()
        let allowed = RateLimitInfo(status: "allowed", type: "five_hour", resetsAt: now.addingTimeInterval(3600), seenAt: now)
        XCTAssertNil(AppStore.limitReset(resultText: "Something broke", limit: allowed, now: now))
        XCTAssertNil(AppStore.limitReset(resultText: nil, limit: nil, now: now))
        XCTAssertNil(AppStore.limitReset(resultText: "Context limit reached", limit: nil, now: now))
        XCTAssertNil(AppStore.limitReset(resultText: "error_during_execution", limit: nil, now: now))
    }

    // MARK: Schedules

    private var newYork: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }

    private func at(_ text: String) -> Date {
        let format = DateFormatter()
        format.calendar = newYork
        format.timeZone = newYork.timeZone
        format.dateFormat = "yyyy-MM-dd HH:mm"
        return format.date(from: text)!
    }

    func testScheduleTiming() {
        var schedule = Schedule(projectID: UUID(), name: "s", prompt: "p")
        schedule.intervalMinutes = 90
        XCTAssertEqual(schedule.next(after: at("2026-12-18 10:00"), calendar: newYork), at("2026-12-18 11:30"))
        schedule.timeOfDay = 9 * 60
        XCTAssertEqual(schedule.next(after: at("2026-12-18 08:00"), calendar: newYork), at("2026-12-18 09:00"))
        XCTAssertEqual(schedule.next(after: at("2026-12-18 09:00"), calendar: newYork), at("2026-12-19 09:00"),
                       "a run at nine is followed by tomorrow's, not by itself")
        // 18 December 2026 is a Friday.
        schedule.weekdays = [2, 3, 4, 5, 6]
        XCTAssertEqual(schedule.next(after: at("2026-12-18 10:00"), calendar: newYork), at("2026-12-21 09:00"))
        schedule.weekdays = [1, 7]
        XCTAssertEqual(schedule.next(after: at("2026-12-18 10:00"), calendar: newYork), at("2026-12-19 09:00"))
        // 02:30 doesn't exist on the night the clocks go forward; the run moves to when they resume.
        schedule.weekdays = nil
        schedule.timeOfDay = 2 * 60 + 30
        XCTAssertEqual(schedule.next(after: at("2027-03-13 12:00"), calendar: newYork), at("2027-03-14 03:00"))
    }

    func testScheduleDescriptions() {
        var schedule = Schedule(projectID: UUID(), name: "s", prompt: "p")
        schedule.intervalMinutes = 120
        XCTAssertEqual(schedule.cadence, "every 2 hours")
        schedule.timeOfDay = 9 * 60
        XCTAssertTrue(schedule.cadence.hasPrefix("every day at "))
        schedule.weekdays = [2, 3, 4, 5, 6]
        XCTAssertTrue(schedule.cadence.hasPrefix("weekdays at "))
        schedule.weekdays = [7, 1]
        XCTAssertTrue(schedule.cadence.hasPrefix("weekends at "))
        XCTAssertEqual(formatInterval(minutes: 1), "every minute")
        XCTAssertEqual(formatInterval(minutes: 1440), "every day")
    }

    // MARK: Search and titles

    func testTitlesSkipLinesThatSayNothing() {
        XCTAssertEqual(AgentTask.title(for: "Fix the login bug\nmore detail"), "Fix the login bug")
        XCTAssertEqual(AgentTask.title(for: "-----------\n\n  Update the README"), "Update the README")
        XCTAssertEqual(AgentTask.title(for: "/code-review and fix issues"), "/code-review and fix issues")
        XCTAssertEqual(AgentTask.title(for: "\n\n"), "Untitled task")
        XCTAssertEqual(AgentTask.title(for: String(repeating: "x", count: 200)).count, 70)
    }

    func testSnippets() {
        XCTAssertEqual(TaskSearch.snippet(of: "KEYCHAIN", in: "a stale Keychain token"), "a stale Keychain token")
        XCTAssertEqual(TaskSearch.snippet(of: "resume", in: "a résumé upload"), "a résumé upload")
        XCTAssertNil(TaskSearch.snippet(of: "absent", in: "nothing here"))
        let long = String(repeating: "before ", count: 30) + "needle" + String(repeating: " after", count: 60)
        let snippet = TaskSearch.snippet(of: "needle", in: long)!
        XCTAssertTrue(snippet.hasPrefix("…") && snippet.hasSuffix("…") && snippet.contains("needle"))
        XCTAssertLessThan(snippet.count, 170)
    }

    func testSearchingALogFindsOnlyWhatTheTranscriptShows() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("optimus-log-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let lines = [
            line(["type": "assistant", "message": ["content": [["type": "text", "text": "She said \"expires\" early."]]]]),
            line(["type": "assistant", "message": ["content": [["type": "tool_use", "id": "t1", "name": "Bash", "input": ["command": "grep -rn refreshToken ."]]]]]),
            line(["type": "result", "is_error": false, "result": "ok", "session_id": "session-with-secret-id"]),
        ]
        try Data(lines.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n").utf8).write(to: file)
        XCTAssertEqual(TaskSearch.firstMatch(of: "refreshtoken", inLog: file.path)?.place, "Bash call")
        XCTAssertEqual(TaskSearch.firstMatch(of: "said \"expires\"", inLog: file.path)?.place, "Claude's reply")
        XCTAssertNil(TaskSearch.firstMatch(of: "secret-id", inLog: file.path), "a session id is bookkeeping")
        XCTAssertNil(TaskSearch.firstMatch(of: "anything", inLog: "/nonexistent/file"))
    }

    // MARK: Small helpers

    func testHelpers() {
        XCTAssertEqual(formatCost(0.004), "$0.00")
        XCTAssertEqual(formatCost(1.236), "$1.24")
        XCTAssertEqual(plainSnippet("**Done** with `a.swift`\n- one"), "Done with a.swift one")
        XCTAssertEqual(shellQuote("it's"), "'it'\\''s'")
        XCTAssertEqual(Git.branchName(for: "Fix the Thing!! (now)", suffix: "ab12"), "optimus/fix-the-thing-now-ab12")
        XCTAssertEqual(Git.branchName(for: "!!!", suffix: "ab12"), "optimus/task-ab12")
    }
}
