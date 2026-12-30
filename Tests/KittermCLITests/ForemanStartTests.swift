import Foundation
import KittermDaemon
import XCTest

@testable import KittermCLI

/// `kitterm foreman start` and the chore rule of `isForeman` — completion
/// conditions 6 and 7 of `docs/goals/foreman-consistency/goal.md`. Each test
/// runs on a scratch daemon in process (`KITTERM_STATE_DIR`, port 0). The
/// pane's shell is a script that writes the first line typed into it to a
/// file and then sleeps, so no test starts a real agent.
final class ForemanStartTests: XCTestCase {
    private var scratch: URL!
    private var server: DaemonServer!
    private var port = 0
    private var typed: String!
    private var work: String!

    override class func setUp() {
        super.setUp()
        // The spawn helper is built beside the test bundle, not on PATH.
        let buildDir = Bundle(for: ForemanStartTests.self).bundleURL.deletingLastPathComponent()
        setenv("PATH", buildDir.path + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? ""), 1)
    }

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("kitterm-foreman-start-\(UUID().uuidString)", isDirectory: true)
        let stateDir = scratch.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        setenv("KITTERM_STATE_DIR", stateDir.path, 1)
        work = try directory("work")

        typed = scratch.appendingPathComponent("typed").path
        let shell = scratch.appendingPathComponent("first-line-shell").path
        try "#!/bin/sh\nIFS= read -r line\nprintf '%s\\n' \"$line\" >> '\(typed!)'\nexec sleep 30\n"
            .write(toFile: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell)
        setenv("SHELL", shell, 1)

        try startServer(agentControl: true)
    }

    override func tearDownWithError() throws {
        try? server?.stop()
        server = nil
        unsetenv("KITTERM_STATE_DIR")
        unsetenv("KITTERM_SESSION_ID")
        setenv("SHELL", "/bin/sh", 1)
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    // MARK: - Condition 6: one pane

    /// One pane named `foreman` in the scope, with the two labels, and the
    /// agent's start line typed at its first prompt. The default agent is
    /// `agy`. The three lines name the session, the scope and the URL.
    func testStartOpensOnePaneWithTheNameTheLabelsAndTheAgent() throws {
        let scope = try directory("work/alpha")

        let lines = try start([scope])

        try waitForCwd(scope)
        let rows = try liveRows()
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        let id = try XCTUnwrap(row["id"] as? String)
        XCTAssertEqual(row["name"] as? String, "foreman")
        XCTAssertEqual(row["labels"] as? [String: String], ["crew": "foreman", "scope": scope])
        XCTAssertEqual((row["cwd"] as? String).map(ProjectStore.canonicalRoot), scope)
        XCTAssertEqual(lines, [
            "session  \(id)",
            "scope    \(scope)",
            "url      http://127.0.0.1:\(port)/?session=\(id)",
            "agent    agy --prompt-interactive \"Run the foreman-loop skill\"",
        ])
        XCTAssertEqual(try typedLines(count: 1), ["agy --prompt-interactive \"Run the foreman-loop skill\""])
    }

    /// The scope is stored as its real path, whatever path names it.
    func testTheScopeLabelIsTheRealPath() throws {
        let scope = try directory("work/alpha")
        let link = scratch.appendingPathComponent("link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: scope)

        _ = try start([link])

        XCTAssertEqual(try liveRows().first?["labels"] as? [String: String], ["crew": "foreman", "scope": scope])
    }

    /// `--agent claude` starts `claude` with the skill's slash command, and
    /// `--json` prints the same four facts as one object.
    func testAgentClaudeStartsTheSkillAndJSONPrintsOneObject() throws {
        let scope = try directory("work/alpha")

        let lines = try start([scope, "--agent", "claude", "--json"])

        XCTAssertEqual(lines.count, 1)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: String])
        let id = try XCTUnwrap(try liveRows().first?["id"] as? String)
        XCTAssertEqual(object, [
            "session": id, "scope": scope, "url": "http://127.0.0.1:\(port)/?session=\(id)",
            "agent": "claude \"/foreman-loop\"",
        ])
        XCTAssertEqual(try typedLines(count: 1), ["claude \"/foreman-loop\""])
    }

    /// No start line carries the round guard or the crew settings: those
    /// bound a crew, not a foreman.
    func testEveryStartLineStartsItsOwnAgentWithNoCrewGuard() {
        XCTAssertEqual(ForemanCommand.startLine(.gemini), "gemini --prompt-interactive \"Run the foreman-loop skill\"")
        for agent in SkillAgent.allCases {
            let line = ForemanCommand.startLine(agent)
            XCTAssertTrue(line.hasPrefix(agent.rawValue + " "), line)
            XCTAssertTrue(line.contains("foreman-loop"), line)
            for word in ["KITTERM_ROUND_GUARD", "--settings", "--policy", "crew-settings", "\n"] {
                XCTAssertFalse(line.contains(word), "\(line) holds \(word)")
            }
        }
    }

    // MARK: - Condition 6: the refusals

    /// A live foreman in the same scope, in a scope above it, or in a scope
    /// below it refuses the start. The message names that session and its
    /// scope, and no session is added.
    func testALiveForemanInTheSameScopeAboveOrBelowRefusesAndChangesNothing() throws {
        let alpha = try directory("work/alpha")
        let below = try directory("work/alpha/inner")
        _ = try start([alpha])
        let holder = try XCTUnwrap(try liveRows().first?["id"] as? String)

        for scope in [alpha, below, work!] {
            XCTAssertThrowsError(try start([scope]), scope) { error in
                XCTAssertTrue(error is ForemanCommand.StartRefused, "\(error)")
                let text = error.localizedDescription
                XCTAssertTrue(text.contains("session \(holder) is a live foreman with the scope \(alpha)"), text)
                XCTAssertTrue(text.contains(scope), text)
                XCTAssertTrue(text.hasSuffix("nothing changed"), text)
            }
        }
        XCTAssertEqual(try liveRows().compactMap { $0["id"] as? String }, [holder])
        XCTAssertEqual(try typedLines(count: 1).count, 1)
    }

    /// A foreman in another scope is no conflict, and neither is a chore's
    /// crew whose slug starts with `foreman-`.
    func testAForemanInAnotherScopeAndAChoreCrewAreNoConflict() throws {
        let alpha = try directory("work/alpha")
        let beta = try directory("work/beta")
        _ = try start([alpha])
        try spawn(name: "foreman-event-driven", cwd: beta,
                  labels: ["crew": "foreman-event-driven", "task": "foreman-event-driven", "pr": "7"])

        _ = try start([beta, "--agent", "gemini"])

        let foremen = try liveRows().filter { ($0["labels"] as? [String: String])?["crew"] == "foreman" }
        XCTAssertEqual(Set(foremen.compactMap { ($0["labels"] as? [String: String])?["scope"] }), [alpha, beta])
    }

    /// A pane labelled before this command, with no `scope:` label, claims
    /// its cwd, as `catch-up` reads it.
    func testAnOldForemanPaneWithNoScopeLabelHoldsItsCwd() throws {
        let alpha = try directory("work/alpha")
        try spawn(name: "foreman-kitterm", cwd: alpha, labels: ["crew": "foreman-kitterm"])
        try waitForCwd(alpha)

        XCTAssertThrowsError(try start([alpha])) { error in
            XCTAssertTrue(error.localizedDescription.contains("with the scope \(alpha)"), error.localizedDescription)
        }
        XCTAssertEqual(try liveRows().count, 1)
    }

    /// The caller's own pane counts: `start` does not leave it out as
    /// `catch-up` does.
    func testTheCallersOwnPaneCountsAsALiveForeman() throws {
        let alpha = try directory("work/alpha")
        _ = try start([alpha])
        let own = try XCTUnwrap(try liveRows().first?["id"] as? String)
        setenv("KITTERM_SESSION_ID", own, 1)

        XCTAssertThrowsError(try start([alpha])) { error in
            XCTAssertTrue(error.localizedDescription.contains("session \(own) is a live foreman"), error.localizedDescription)
        }
        XCTAssertEqual(try liveRows().count, 1)
    }

    /// A scope that cannot be a label value opens no pane: the pane would
    /// have no `scope:` label. The reason names the allowed characters.
    func testAScopeWithASpaceIsRefusedBeforeAnyPaneOpens() throws {
        let spaced = try directory("work/with space")

        XCTAssertThrowsError(try start([spaced])) { error in
            let text = error.localizedDescription
            XCTAssertTrue(text.contains("the scope \(spaced) cannot be the value of the scope: label"), text)
            XCTAssertTrue(text.contains("1 to 256 characters of a-z, A-Z, 0-9 and . _ - : /"), text)
            XCTAssertTrue(text.contains("no space"), text)
        }
        XCTAssertEqual(try liveRows().count, 0)
    }

    func testAScopeThatIsNoDirectoryIsRefused() throws {
        let file = scratch.appendingPathComponent("a-file").path
        try "x".write(toFile: file, atomically: true, encoding: .utf8)
        for path in [file, work + "/absent"] {
            XCTAssertThrowsError(try start([path])) { error in
                XCTAssertEqual(error.localizedDescription, "no such directory: \(path)")
            }
        }
        XCTAssertEqual(try liveRows().count, 0)
    }

    /// A daemon that does not answer, and a state directory with no port
    /// file, each say what to do.
    func testADaemonThatDoesNotAnswerPrintsTheReason() throws {
        XCTAssertThrowsError(try ForemanCommand.start([work, "--port", "1"]) { _ in }) { error in
            XCTAssertTrue(error.localizedDescription.hasPrefix("foreman start: no answer on port 1 ("), error.localizedDescription)
        }
        try server.stop()
        server = nil
        try? FileManager.default.removeItem(at: DaemonPaths.portFile)
        XCTAssertThrowsError(try ForemanCommand.start([work]) { _ in }) { error in
            XCTAssertEqual(
                error.localizedDescription,
                "foreman start: no port file at \(DaemonPaths.portFile.path); start the daemon or pass --port\nnothing changed"
            )
        }
    }

    /// A daemon with no `--agent-control` refuses the spawn; the reason
    /// names the flag.
    func testADaemonWithNoAgentControlNamesTheFlag() throws {
        try server.stop()
        try startServer(agentControl: false)

        XCTAssertThrowsError(try start([work])) { error in
            let text = error.localizedDescription
            XCTAssertTrue(text.contains("answered 403 to POST /api/sessions"), text)
            XCTAssertTrue(text.contains("start the daemon with --agent-control"), text)
        }
        XCTAssertEqual(try liveRows().count, 0)
    }

    func testUsageErrors() {
        for args in [[], ["a", "b"], [work!, "--agent"], [work!, "--agent", "cursor"], [work!, "--port", "0"]] {
            XCTAssertThrowsError(try ForemanCommand.start(args) { _ in }, "\(args)") { error in
                guard case CLIError.usage = error else { return XCTFail("\(args): \(error)") }
            }
        }
        XCTAssertThrowsError(try ForemanCommand.start([work, "--scope", work]) { _ in }) { error in
            guard case CLIError.unknownOption = error else { return XCTFail("\(error)") }
        }
        XCTAssertNil(HelpRequest.decide(["foreman", "start", "/x", "--agent", "-h"]))
        XCTAssertEqual(HelpRequest.decide(["foreman", "start", "--help"]), .command("foreman"))
    }

    // MARK: - Condition 7: a chore's crew is no foreman

    func testAChoreCrewIsNoForemanAndAnOldForemanPaneStaysOne() {
        let chore = ["crew": "foreman-event-driven", "task": "foreman-event-driven"]
        XCTAssertFalse(ForemanCommand.isForeman(chore))
        XCTAssertFalse(ForemanCommand.isForeman(chore.merging(["pr": "219"]) { $1 }))
        // `round open <root> foreman-event-driven --chore --task fix-watch`.
        XCTAssertFalse(ForemanCommand.isForeman(["crew": "foreman-event-driven", "task": "fix-watch", "pr": "219"]))
        XCTAssertFalse(ForemanCommand.isForeman(["crew": "foreman-event-driven", "pr": "219"]))
        // A pane a foreman labelled by hand before `foreman start`.
        XCTAssertTrue(ForemanCommand.isForeman(["crew": "foreman-kitterm"]))
        XCTAssertTrue(ForemanCommand.isForeman(["crew": "foreman-kitterm", "scope": "/work"]))
        XCTAssertTrue(ForemanCommand.isForeman(["crew": "foreman-kitterm", "task": "other"]))
        XCTAssertTrue(ForemanCommand.isForeman(["crew": "foreman", "task": "foreman"]))
    }

    /// `crew:foreman` always reads as a foreman's own pane, so no round
    /// opens for a goal or a chore with the slug `foreman`.
    func testRoundOpenRefusesTheSlugForeman() throws {
        for args in [["/root", "foreman", "--task", "an-item"], ["/root", "foreman", "--chore"]] {
            XCTAssertThrowsError(try RoundCommand.Options.parse(args), "\(args)") { error in
                guard case CLIError.usage(let text) = error else { return XCTFail("\(error)") }
                XCTAssertTrue(text.hasPrefix("the slug foreman is reserved"), text)
            }
        }
        XCTAssertEqual(try RoundCommand.Options.parse(["/root", "foreman-event-driven", "--chore"]).slug, "foreman-event-driven")
    }

    /// `catch-up` never names the crew of the chore `foreman-event-driven`
    /// as the predecessor: not its archive, which is newer than the
    /// foreman's, and not its live session.
    func testCatchUpNeverNamesAChoreCrewAsThePredecessor() throws {
        let alpha = try directory("work/alpha")
        let chore = ["crew": "foreman-event-driven", "task": "foreman-event-driven", "pr": "219"]
        let foreman = "22222222-2222-4222-8222-222222222222"
        let archivedChore = "44444444-4444-4444-8444-444444444444"
        let liveChore = "55555555-5555-4555-8555-555555555555"
        try archive(archivedChore, name: "foreman-event-driven", labels: chore, cwd: alpha, archivedAt: 1_790_400_000_000)

        // The chore's archive alone: the scope never had a foreman.
        var lines = try catchUp(scope: alpha, live: .rows([]))
        XCTAssertTrue(lines.contains("none: no session labelled crew:foreman in this scope"), "\(lines)")
        XCTAssertFalse(lines.contains { $0.contains(archivedChore) })

        // With an older foreman's archive, that one is the predecessor.
        try archive(foreman, name: "foreman", labels: ["crew": "foreman", "scope": alpha], cwd: alpha,
                    archivedAt: 1_790_300_000_000)
        lines = try catchUp(scope: alpha, live: .rows([]))
        XCTAssertTrue(lines.contains { $0.hasPrefix("\(foreman)  foreman  archived ") }, "\(lines)")
        XCTAssertFalse(lines.contains { $0.contains(archivedChore) })

        // The chore's live session is no live foreman either.
        let row: [String: Any] = [
            "id": liveChore, "name": "foreman-event-driven", "labels": chore, "cwd": alpha,
            "mergedState": "working", "lastOutputAt": 1_790_900_000_000,
        ]
        lines = try catchUp(scope: alpha, live: .rows([row]))
        XCTAssertTrue(lines.contains { $0.hasPrefix("\(foreman)  foreman  archived ") }, "\(lines)")
        XCTAssertFalse(lines.contains { $0.contains(liveChore) })
        XCTAssertFalse(lines.contains { $0.hasPrefix("conflict:") })
    }

    // MARK: - Helpers

    private func startServer(agentControl: Bool) throws {
        server = DaemonServer(config: DaemonConfig(port: 0, agentControl: agentControl))
        try server.start()
        port = try XCTUnwrap(server.boundPort)
    }

    /// A directory under the scratch directory, as its real path.
    private func directory(_ name: String) throws -> String {
        let url = scratch.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return ProjectStore.canonicalRoot(url.path)
    }

    private func start(_ args: [String]) throws -> [String] {
        var lines: [String] = []
        try ForemanCommand.run(["start", "--port", String(port)] + args) { lines.append($0) }
        return lines
    }

    private func catchUp(scope: String, live: ForemanCommand.Live) throws -> [String] {
        var lines: [String] = []
        try ForemanCommand.catchUp(
            ["--scope", scope], live: { live }, ownSession: nil, timeZone: TimeZone(identifier: "UTC")!
        ) { lines.append($0) }
        return lines
    }

    private func liveRows() throws -> [[String: Any]] {
        try RoundCommand.sessions(MCPHTTPClient(port: port)).get().filter(RoundCommand.isLive)
    }

    /// The spawn helper changes into the pane's directory after `posix_spawn`,
    /// so a new pane reports the daemon's own directory for its first moments.
    /// Waits until a live pane reports `scope` as its cwd; fails after 5 s.
    private func waitForCwd(_ scope: String) throws {
        let deadline = Date().addingTimeInterval(5)
        repeat {
            let reached = try liveRows().contains {
                ($0["cwd"] as? String).map(ProjectStore.canonicalRoot) == scope
            }
            if reached { return }
            usleep(50_000)
        } while Date() < deadline
        XCTFail("no live pane reached the cwd \(scope) within 5 s")
    }

    /// A session the test opens itself, as `round open` or a hand does.
    private func spawn(name: String, cwd: String, labels: [String: String]) throws {
        let call = MCPTools.Call(method: "POST", path: "/api/sessions", jsonBody: [
            "name": name, "cwd": cwd, "labels": labels,
        ])
        guard case .success(let status, _, _) = MCPHTTPClient(port: port).send(call, timeout: 10), status < 300 else {
            return XCTFail("POST /api/sessions failed")
        }
    }

    /// The first lines typed into the panes, once `count` of them are there.
    private func typedLines(count: Int) throws -> [String] {
        let deadline = Date().addingTimeInterval(10)
        var lines: [String] = []
        repeat {
            lines = ((try? String(contentsOfFile: typed, encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
            if lines.count >= count { break }
            usleep(50_000)
        } while Date() < deadline
        return lines
    }

    private func archive(_ id: String, name: String, labels: [String: String], cwd: String, archivedAt: Int) throws {
        let record: [String: Any] = [
            "version": 1, "id": id, "name": name, "labels": labels, "cwd": cwd, "shell": "/bin/zsh",
            "archivedAt": archivedAt, "commands": [[String: Any]](), "marks": [[String: Any]](),
        ]
        let dir = DaemonPaths.archiveDirectory.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: record).write(to: dir.appendingPathComponent("archive.json"))
    }
}
