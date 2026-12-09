import Foundation
import XCTest

@testable import KittermCLI

/// Tests covering Antigravity CLI (`agy`) screen-state detection, round guard
/// (`PreToolUse` camelCase `toolCall`), hook installer & relay, statusline
/// installer, and skills directory defaults.
final class AgyCLIIntegrationTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kitterm-agy-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - ScreenState for Antigravity CLI

    func testAgyScreenStates() {
        let trust = ScreenState.evaluate(
            lines: [
                "Do you trust this workspace?",
                "  Yes, trust this workspace",
                "  No",
            ],
            cursor: .init(row: 1, col: 0, visible: true),
            foregroundProgram: "agy"
        )
        XCTAssertEqual(trust.state, .trustDialog)

        let perm = ScreenState.evaluate(
            lines: [
                "run_command: git push origin feat",
                "  Allow this tool",
                "  Always Allow",
            ],
            cursor: .init(row: 1, col: 0, visible: true),
            foregroundProgram: "agy"
        )
        XCTAssertEqual(perm.state, .permissionDialog)

        let working = ScreenState.evaluate(
            lines: [
                "Thinking... esc to interrupt",
                "❯ ",
            ],
            cursor: .init(row: 1, col: 2, visible: true),
            foregroundProgram: "agy"
        )
        XCTAssertEqual(working.state, .working)

        let ownJob = ScreenState.evaluate(
            lines: [
                "❯ ",
                "READY · Gemini 4 Neon (High) · 2 background tasks",
            ],
            cursor: .init(row: 0, col: 2, visible: true),
            foregroundProgram: "agy"
        )
        XCTAssertEqual(ownJob.state, .waitingOnOwnJob)

        let emptyChevron = ScreenState.evaluate(
            lines: ["❯ {dim}Ask anything{/dim}"],
            cursor: .init(row: 0, col: 2, visible: true),
            foregroundProgram: "agy"
        )
        XCTAssertEqual(emptyChevron.state, .promptEmpty)

        let emptyBox = ScreenState.evaluate(
            lines: ["│ > Ask anything │"],
            cursor: .init(row: 0, col: 4, visible: true),
            foregroundProgram: "agy"
        )
        XCTAssertEqual(emptyBox.state, .promptEmpty)

        let typed = ScreenState.evaluate(
            lines: ["❯ run swift test"],
            cursor: .init(row: 0, col: 16, visible: true),
            foregroundProgram: "agy"
        )
        XCTAssertEqual(typed.state, .promptHasText)

        let exited = ScreenState.evaluate(
            lines: ["❯ "],
            cursor: .init(row: 0, col: 2, visible: true),
            foregroundProgram: nil
        )
        XCTAssertEqual(exited.state, .agentExited)
    }

    // MARK: - RoundGuard for Antigravity PreToolUse

    private static let stubGit: RoundGuard.Git = { args, _ in
        switch args {
        case ["symbolic-ref", "--short", "HEAD"]: return "goal/x"
        case ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"]: return "origin/main"
        default: return nil
        }
    }

    private func runGuard(_ object: [String: Any]) -> (code: Int32, out: [String], err: [String]) {
        let data = try! JSONSerialization.data(withJSONObject: object)
        var out: [String] = [], err: [String] = []
        let code = RoundGuard.run([], input: { data }, git: Self.stubGit, out: { out.append($0) }, err: { err.append($0) })
        return (code, out, err)
    }

    func testRoundGuardHandlesAgyPreToolUse() throws {
        for cmd in ["git push --force origin goal/x", "git push origin main", "gh pr merge 12", "kitterm restart"] {
            let res = runGuard([
                "hookEventName": "PreToolUse",
                "cwd": "/repo",
                "toolCall": ["id": "t1", "name": "run_command", "args": ["CommandLine": cmd]],
            ])
            XCTAssertEqual(res.code, 0)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(res.out.first).utf8)) as? [String: Any])
            XCTAssertEqual(json["decision"] as? String, "deny", "expected deny for: \(cmd)")
            XCTAssertNotNil(json["reason"] as? String)
        }

        let okShell = runGuard([
            "hookEventName": "PreToolUse",
            "cwd": "/repo",
            "toolCall": ["id": "t2", "name": "run_command", "args": ["CommandLine": "git push origin goal/x"]],
        ])
        XCTAssertEqual(okShell.code, 0)
        XCTAssertEqual(okShell.out, [#"{"decision":"allow"}"#])

        for path in [".github/workflows/ci.yml", "docs/goals/demo/goal.md", "docs/goals/demo/corpus/00-req.md"] {
            let res = runGuard([
                "hookEventName": "PreToolUse",
                "cwd": "/repo",
                "toolCall": ["id": "t3", "name": "edit_file", "args": ["Path": path]],
            ])
            XCTAssertEqual(res.code, 0)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(res.out.first).utf8)) as? [String: Any])
            XCTAssertEqual(json["decision"] as? String, "deny", "expected deny for protected path: \(path)")
        }

        let okEdit = runGuard([
            "hookEventName": "PreToolUse",
            "cwd": "/repo",
            "toolCall": ["id": "t4", "name": "write_file", "args": ["Path": "Sources/KittermCLI/ScreenState.swift"]],
        ])
        XCTAssertEqual(okEdit.code, 0)
        XCTAssertEqual(okEdit.out, [#"{"decision":"allow"}"#])
    }

    // MARK: - HooksCommand install & relay for Antigravity

    func testHooksInstallDefaultsToAgyAndPreservesOtherGroups() throws {
        let hooksFile = tempDir.appendingPathComponent("hooks.json")
        let initial: [String: Any] = [
            "my-linter": [
                "PostToolUse": [
                    ["matcher": "write_file", "hooks": [["type": "command", "command": "echo lint"]]]
                ]
            ]
        ]
        try JSONSerialization.data(withJSONObject: initial).write(to: hooksFile)

        var first: [String] = []
        try HooksCommand.run(["install", "--dir", tempDir.path]) { first.append($0) }
        XCTAssertEqual(first, ["updated \(hooksFile.path)"])

        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: hooksFile)) as? [String: Any])
        XCTAssertNotNil(parsed["my-linter"])
        let kitterm = try XCTUnwrap(parsed["kitterm"] as? [String: Any])
        XCTAssertNotNil(kitterm["SessionStart"])
        XCTAssertNotNil(kitterm["PreInvocation"])
        XCTAssertNotNil(kitterm["PreToolUse"])
        XCTAssertNotNil(kitterm["Stop"])

        var second: [String] = []
        try HooksCommand.run(["install", "--dir", tempDir.path]) { second.append($0) }
        XCTAssertEqual(second, ["unchanged \(hooksFile.path)"])
    }

    func testHooksRelayHandlesAgyDecisionsAndGuard() throws {
        // Outside kitterm: PreToolUse & Stop still return {"decision":"allow"}
        var preOut: [String] = []
        let preCode = try HooksCommand.relay(
            [],
            input: { Data(#"{"hookEventName":"PreToolUse","toolCall":{"name":"read_file","args":{"Path":"/tmp/a"}}}"#.utf8) },
            sessionID: nil, roundGuardEnabled: false, portProvider: { 3418 },
            post: { _, _, _ in XCTFail("should not post without sessionID"); return nil },
            out: { preOut.append($0) }
        )
        XCTAssertEqual(preCode, 0)
        XCTAssertEqual(preOut, [#"{"decision":"allow"}"#])

        var stopOut: [String] = []
        let stopCode = try HooksCommand.relay(
            [],
            input: { Data(#"{"hookEventName":"Stop","fullyIdle":true}"#.utf8) },
            sessionID: nil, roundGuardEnabled: false, portProvider: { 3418 },
            post: { _, _, _ in XCTFail("should not post without sessionID"); return nil },
            out: { stopOut.append($0) }
        )
        XCTAssertEqual(stopCode, 0)
        XCTAssertEqual(stopOut, [#"{"decision":"allow"}"#])

        // Crew guard enabled: dangerous run_command returns {"decision":"deny"} and skips POST
        var denyOut: [String] = []
        let denyCode = try HooksCommand.relay(
            [],
            input: { Data(#"{"hookEventName":"PreToolUse","cwd":"/repo","toolCall":{"name":"run_command","args":{"CommandLine":"gh pr merge 5"}}}"#.utf8) },
            sessionID: UUID().uuidString, roundGuardEnabled: true, portProvider: { 3418 },
            post: { _, _, _ in XCTFail("blocked command must not post"); return nil },
            out: { denyOut.append($0) }
        )
        XCTAssertEqual(denyCode, 0)
        let denyJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(denyOut.first).utf8)) as? [String: Any])
        XCTAssertEqual(denyJSON["decision"] as? String, "deny")

        // Safe PreToolUse relays cleanly and prints daemon decision
        var postedPort: Int?
        var okOut: [String] = []
        let okCode = try HooksCommand.relay(
            [],
            input: { Data(#"{"hookEventName":"PreToolUse","cwd":"/repo","conversationId":"c1","transcriptPath":"/tmp/t.jsonl","toolCall":{"name":"run_command","args":{"CommandLine":"swift test"}}}"#.utf8) },
            sessionID: UUID().uuidString, roundGuardEnabled: true, portProvider: { 3418 },
            post: { port, _, _ in postedPort = port; return Data(#"{"decision":"allow"}"#.utf8) },
            out: { okOut.append($0) }
        )
        XCTAssertEqual(okCode, 0)
        XCTAssertEqual(postedPort, 3418)
        XCTAssertEqual(okOut, [#"{"decision":"allow"}"#])
    }

    // MARK: - StatuslineCommand for Antigravity

    func testStatuslineInstallForAgySetsStackWithDefaultAndIsIdempotent() throws {
        var first: [String] = []
        try StatuslineCommand.run(["install", "--agent", "agy", "--dir", tempDir.path]) { first.append($0) }
        let wrapperFile = tempDir.appendingPathComponent(StatuslineCommand.wrapperName)
        let settingsFile = tempDir.appendingPathComponent("settings.json")

        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: wrapperFile.path))
        let settings = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settingsFile)) as? [String: Any])
        let statusLine = try XCTUnwrap(settings["statusLine"] as? [String: Any])
        XCTAssertEqual(statusLine["type"] as? String, "command")
        XCTAssertEqual(statusLine["command"] as? String, wrapperFile.path)
        XCTAssertEqual(statusLine["stack_with_default"] as? Bool, true)

        let script = try String(contentsOf: wrapperFile, encoding: .utf8)
        XCTAssertTrue(script.contains("tool_confirmation_pending"))
        XCTAssertTrue(script.contains("/api/usage/limits"))

        var second: [String] = []
        try StatuslineCommand.run(["install", "--agent", "agy", "--dir", tempDir.path]) { second.append($0) }
        XCTAssertTrue(second.contains("unchanged \(wrapperFile.path)"))
        XCTAssertTrue(second.contains("unchanged \(settingsFile.path)"))
    }

    // MARK: - SkillsCommand default directory

    func testSkillsInstallDefaultsToAgyConfigSkills() {
        XCTAssertTrue(SkillsCommand.defaultDirectory.hasSuffix("/.gemini/config/skills"))
        XCTAssertTrue(SkillsCommand.agyDefaultDirectory.hasSuffix("/.gemini/config/skills"))
        XCTAssertTrue(SkillsCommand.geminiDefaultDirectory.hasSuffix("/.gemini/skills"))
        XCTAssertTrue(SkillsCommand.claudeDefaultDirectory.hasSuffix("/.claude/skills"))
    }
}
