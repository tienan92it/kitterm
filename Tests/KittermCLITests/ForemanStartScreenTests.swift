import Foundation
import KittermDaemon
import XCTest

@testable import KittermCLI

/// The look of `kitterm foreman start` at its new pane: the trust question,
/// an agent that runs, and no known state. Each test runs on a scratch
/// daemon in process (`KITTERM_STATE_DIR`, port 0). The pane's shell is a
/// script that writes the first line typed into it to a file, draws a
/// screen, and then writes every later byte of its input to the same file.
/// No test starts a real agent, and the file shows what the command typed.
final class ForemanStartScreenTests: XCTestCase {
    private var scratch: URL!
    private var server: DaemonServer!
    private var port = 0
    private var typed: String!
    private var scope: String!

    override class func setUp() {
        super.setUp()
        // The spawn helper is built beside the test bundle, not on PATH.
        let buildDir = Bundle(for: ForemanStartScreenTests.self).bundleURL.deletingLastPathComponent()
        setenv("PATH", buildDir.path + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? ""), 1)
    }

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("kitterm-foreman-screen-\(UUID().uuidString)", isDirectory: true)
        let stateDir = scratch.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        setenv("KITTERM_STATE_DIR", stateDir.path, 1)
        let work = scratch.appendingPathComponent("work/alpha", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        scope = ProjectStore.canonicalRoot(work.path)
        typed = scratch.appendingPathComponent("typed").path

        server = DaemonServer(config: DaemonConfig(port: 0, agentControl: true))
        try server.start()
        port = try XCTUnwrap(server.boundPort)
    }

    override func tearDownWithError() throws {
        try? server?.stop()
        server = nil
        unsetenv("KITTERM_STATE_DIR")
        setenv("SHELL", "/bin/sh", 1)
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    // MARK: - The trust question

    /// The pane shows the real trust screen of Claude Code (the fixture
    /// `trust-dialog-1`). The command prints the four lines and one more,
    /// which names the question and the pane's URL, and it returns before
    /// the time ends.
    func testTheTrustQuestionAddsOneLineThatNamesThePane() throws {
        try shell(draw: "cat '\(try screenFile("trust", trustScreen()))'")

        let began = Date()
        let lines = try start([scope, "--agent", "claude"], look: .init(wait: 8, poll: 0.1))

        XCTAssertLessThan(Date().timeIntervalSince(began), 8)
        let id = try sessionID()
        let url = "http://127.0.0.1:\(port)/?session=\(id)"
        XCTAssertEqual(lines, [
            "session  \(id)",
            "scope    \(scope!)",
            "url      \(url)",
            "agent    claude \"/foreman-loop\"",
            "state    the agent waits for your answer to its trust question about this folder; "
                + "answer it in the pane at \(url)",
        ])
        try assertOnlyTheStartLineWasTyped("claude \"/foreman-loop\"")
    }

    /// `--json` carries the same fact in one new field, and the four
    /// present fields are as before.
    func testJSONCarriesTheStateInOneNewField() throws {
        try shell(draw: "cat '\(try screenFile("trust", trustScreen()))'")

        let lines = try start([scope, "--agent", "claude", "--json"], look: .init(wait: 8, poll: 0.1))

        XCTAssertEqual(lines.count, 1)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: String])
        let id = try sessionID()
        XCTAssertEqual(object, [
            "session": id, "scope": scope, "url": "http://127.0.0.1:\(port)/?session=\(id)",
            "agent": "claude \"/foreman-loop\"", "state": "trust-question",
        ])
    }

    /// A trust screen that is half drawn: the fixture's rows up to
    /// `❯ No, exit`, with the cursor on that row and `claude` in the
    /// foreground. The real screen draws the mark in the second column, so
    /// the rules read no state there; with the mark in the first column
    /// they read a prompt. One read of either is no answer, and the whole
    /// screen then gives the trust question.
    func testAHalfDrawnTrustScreenIsStillTheTrustQuestion() throws {
        let screen = trustScreen()
        let cut = try XCTUnwrap(screen.firstIndex { $0.contains("❯ No, exit") })
        let cursor = ScreenState.Cursor(row: cut, col: 1, visible: false)

        let half = ScreenState.evaluate(lines: Array(screen[...cut]), cursor: cursor, foregroundProgram: "claude")
        let whole = ScreenState.evaluate(lines: screen, cursor: cursor, foregroundProgram: "claude")

        XCTAssertEqual(half.state, .unknown, half.rule)
        XCTAssertEqual(whole.state, .trustDialog, whole.rule)
        var watch = ForemanCommand.StartWatch()
        XCTAssertNil(watch.take(half.state))
        XCTAssertEqual(watch.take(whole.state), .trustQuestion)

        let flush = screen[...cut].map { $0.hasPrefix(" ❯") ? String($0.dropFirst()) : $0 }
        let prompt = ScreenState.evaluate(lines: flush, cursor: cursor, foregroundProgram: "claude")
        XCTAssertEqual(prompt.state, .promptHasText, prompt.rule)
        watch = ForemanCommand.StartWatch()
        XCTAssertNil(watch.take(prompt.state))
        XCTAssertEqual(watch.take(whole.state), .trustQuestion)
    }

    /// One prompt state is not an agent that runs; two in a row are. A
    /// trust question after one prompt state is the trust question.
    func testAPromptStateCountsOnlyOnTwoReadsInARow() {
        var watch = ForemanCommand.StartWatch()
        XCTAssertNil(watch.take(.promptHasText))
        XCTAssertEqual(watch.take(.trustDialog), .trustQuestion)

        watch = ForemanCommand.StartWatch()
        XCTAssertNil(watch.take(.agentExited))
        XCTAssertNil(watch.take(.promptEmpty))
        XCTAssertNil(watch.take(nil))
        XCTAssertNil(watch.take(.promptHasText))
        XCTAssertNil(watch.take(.unknown))
        XCTAssertNil(watch.take(.promptEmpty))
        XCTAssertEqual(watch.take(.promptHasText), .running)

        for state in [ScreenState.Value.working, .waitingOnOwnJob, .permissionDialog] {
            watch = ForemanCommand.StartWatch()
            XCTAssertEqual(watch.take(state), .running, state.rawValue)
        }
    }

    // MARK: - An agent that runs

    /// The pane shows a turn in progress. The command returns at once,
    /// with the four lines of before and `running` in the object.
    func testAnAgentThatRunsReturnsAtOnceWithTheFourLines() throws {
        try shell(draw: "printf '%s\\n' '✻ Churning… (2s · thinking)'")

        let began = Date()
        let lines = try start([scope, "--agent", "claude"], look: .init(wait: 8, poll: 0.1))

        XCTAssertLessThan(Date().timeIntervalSince(began), 8)
        let id = try sessionID()
        XCTAssertEqual(lines, [
            "session  \(id)",
            "scope    \(scope!)",
            "url      http://127.0.0.1:\(port)/?session=\(id)",
            "agent    claude \"/foreman-loop\"",
        ])
        XCTAssertEqual(
            ForemanCommand.agentState(session: id, client: MCPHTTPClient(port: port), look: .init(wait: 2, poll: 0.1)),
            .running
        )
        try assertOnlyTheStartLineWasTyped("claude \"/foreman-loop\"")
    }

    // MARK: - No known state

    /// The pane shows nothing that a rule knows. After the time, one line
    /// says so and names the pane; the command does not throw.
    func testNoKnownStateInTheTimeSaysSoInOneLine() throws {
        try shell(draw: "printf '%s\\n' 'no agent draws here'")

        let lines = try start([scope], look: .init(wait: 0.6, poll: 0.1))

        let id = try sessionID()
        let url = "http://127.0.0.1:\(port)/?session=\(id)"
        XCTAssertEqual(lines.count, 5)
        XCTAssertEqual(
            lines.last,
            "state    not known: the pane showed no known agent screen in 0.6 s; look at the pane at \(url)"
        )
        let json = try ForemanCommand.Started(
            session: id, scope: scope, url: url, agent: "agy", state: .unknown, waited: 10
        )
        XCTAssertTrue(json.lines[4].contains("in 10 s; look at the pane at"), json.lines[4])
        XCTAssertTrue(try json.json().contains("\"state\":\"unknown\""))
        try assertOnlyTheStartLineWasTyped("agy --prompt-interactive \"Run the foreman-loop skill\"")
    }

    /// A read that fails is no known state, and never an error: here the
    /// session does not exist.
    func testAReadThatFailsIsNoKnownState() {
        let state = ForemanCommand.agentState(
            session: "00000000-0000-4000-8000-000000000000", client: MCPHTTPClient(port: port),
            look: .init(wait: 0.3, poll: 0.1)
        )
        XCTAssertEqual(state, .unknown)
    }

    // MARK: - The dispatch

    /// The command line's entry looks at the pane, for 10 s at most; a
    /// call with no look prints the four lines only.
    func testTheCommandLineLooksAndACallWithNoLookDoesNot() throws {
        XCTAssertEqual(ForemanCommand.StartLook.standard, .init(wait: 10, poll: 0.25))
        try shell(draw: "cat '\(try screenFile("trust", trustScreen()))'")

        var lines: [String] = []
        try ForemanCommand.runFromCommandLine(["start", "--port", String(port), scope]) { lines.append($0) }
        XCTAssertEqual(lines.count, 5)
        XCTAssertTrue(lines[4].hasPrefix("state    the agent waits for your answer"), lines[4])

        try server.stop()
        server = DaemonServer(config: DaemonConfig(port: 0, agentControl: true))
        try server.start()
        port = try XCTUnwrap(server.boundPort)
        lines = []
        try ForemanCommand.run(["start", "--port", String(port), scope]) { lines.append($0) }
        XCTAssertEqual(lines.count, 4)
    }

    // MARK: - Helpers

    private func start(_ args: [String], look: ForemanCommand.StartLook) throws -> [String] {
        var lines: [String] = []
        try ForemanCommand.run(["start", "--port", String(port)] + args, startLook: look) { lines.append($0) }
        return lines
    }

    private func sessionID() throws -> String {
        let rows = try RoundCommand.sessions(MCPHTTPClient(port: port)).get().filter(RoundCommand.isLive)
        XCTAssertEqual(rows.count, 1)
        return try XCTUnwrap(rows.first?["id"] as? String)
    }

    /// The pane's shell: the first line goes to the `typed` file, `draw`
    /// puts a screen on the pane, and every later byte goes to the file.
    private func shell(draw: String) throws {
        let path = scratch.appendingPathComponent("drawing-shell").path
        try """
            #!/bin/sh
            IFS= read -r line
            printf '%s\\n' "$line" >> '\(typed!)'
            \(draw)
            exec cat >> '\(typed!)'

            """.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        setenv("SHELL", path, 1)
    }

    /// The rows of the trust question in the fixture `trust-dialog-1`, a
    /// real screen of Claude Code 2.1.292.
    private func trustScreen() -> [String] {
        let url = CLIFixture.repositoryRoot
            .appendingPathComponent("Tests/KittermCLITests/Fixtures/screen-state/trust-dialog-1.json")
        guard let data = try? Data(contentsOf: url),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let lines = object["lines"] as? [String],
              let top = lines.firstIndex(where: { $0.hasPrefix("────") })
        else {
            XCTFail("the fixture trust-dialog-1 has no screen")
            return []
        }
        return Array(lines[top...])
    }

    private func screenFile(_ name: String, _ lines: [String]) throws -> String {
        let path = scratch.appendingPathComponent("screen-\(name)").path
        try (lines.joined(separator: "\n") + "\n")
            .write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    /// The `typed` file holds the start line and nothing more, also a short
    /// time after the command returned.
    private func assertOnlyTheStartLineWasTyped(_ line: String, file: StaticString = #filePath, line at: UInt = #line) throws {
        usleep(300_000)
        let text = try String(contentsOfFile: typed, encoding: .utf8)
        XCTAssertEqual(text, line + "\n", file: file, line: at)
    }
}
