import Foundation
import XCTest

@testable import KittermCLI

/// Tests covering Gemini CLI screen-state detection, round guard (`BeforeTool`),
/// hook installer & relay, and Gemini skills defaults.
final class GeminiCLIIntegrationTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kitterm-gemini-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - ScreenState for Gemini CLI

    func testGeminiScreenStates() {
        // Trust dialog
        let trust = ScreenState.evaluate(
            lines: [
                "Do you trust this folder?",
                "  Trust folder (kitterm)",
                "  Don't trust",
            ],
            cursor: .init(row: 1, col: 0, visible: true),
            foregroundProgram: "gemini"
        )
        XCTAssertEqual(trust.state, .trustDialog)

        // Permission dialog
        let perm = ScreenState.evaluate(
            lines: [
                "Run shell command: swift test",
                "  Allow once",
                "  Allow for this session",
            ],
            cursor: .init(row: 1, col: 0, visible: true),
            foregroundProgram: "gemini"
        )
        XCTAssertEqual(perm.state, .permissionDialog)

        // Working spinner
        let working = ScreenState.evaluate(
            lines: [
                "⠙ Thinking... (esc to cancel, 12s)",
                "│ > Type your message or @path/to/file │",
            ],
            cursor: .init(row: 1, col: 4, visible: true),
            foregroundProgram: "gemini"
        )
        XCTAssertEqual(working.state, .working)

        // Empty prompt (with placeholder)
        let empty = ScreenState.evaluate(
            lines: [
                "│ > Type your message or @path/to/file │",
            ],
            cursor: .init(row: 0, col: 4, visible: true),
            foregroundProgram: "gemini"
        )
        XCTAssertEqual(empty.state, .promptEmpty)

        // Bare empty prompt
        let bare = ScreenState.evaluate(
            lines: ["> "],
            cursor: .init(row: 0, col: 2, visible: true),
            foregroundProgram: "gemini"
        )
        XCTAssertEqual(bare.state, .promptEmpty)

        // Typed text in prompt
        let typed = ScreenState.evaluate(
            lines: ["│ > fix the failing test │"],
            cursor: .init(row: 0, col: 24, visible: true),
            foregroundProgram: "gemini"
        )
        XCTAssertEqual(typed.state, .promptHasText)

        // Exited Gemini CLI falls back to agentExited
        let exited = ScreenState.evaluate(
            lines: ["> "],
            cursor: .init(row: 0, col: 2, visible: true),
            foregroundProgram: nil
        )
        XCTAssertEqual(exited.state, .agentExited)
    }

    // MARK: - RoundGuard for Gemini BeforeTool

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

    func testRoundGuardHandlesGeminiBeforeToolShellAndFiles() {
        // Refuses force push, base push, gh pr merge, kitterm stop
        for cmd in ["git push --force origin goal/x", "git push origin main", "gh pr merge 12", "kitterm restart"] {
            let res = runGuard([
                "hook_event_name": "BeforeTool",
                "tool_name": "run_shell_command",
                "tool_input": ["command": cmd],
                "cwd": "/repo",
            ])
            XCTAssertEqual(res.code, 2, "expected refusal for: \(cmd)")
            XCTAssertFalse(res.err.isEmpty)
        }

        // Allows safe shell command and prints {} for Gemini BeforeTool
        let okShell = runGuard([
            "hook_event_name": "BeforeTool",
            "tool_name": "run_shell_command",
            "tool_input": ["command": "git push origin goal/x"],
            "cwd": "/repo",
        ])
        XCTAssertEqual(okShell.code, 0)
        XCTAssertEqual(okShell.out, ["{}"])

        // Refuses protected file edits via write_file / replace
        for path in [".github/workflows/ci.yml", "docs/goals/demo/goal.md", "docs/goals/demo/corpus/00-req.md"] {
            let res = runGuard([
                "hook_event_name": "BeforeTool",
                "tool_name": "write_file",
                "tool_input": ["file_path": path],
                "cwd": "/repo",
            ])
            XCTAssertEqual(res.code, 2, "expected refusal for protected path: \(path)")
        }

        // Allows ordinary source edit
        let okEdit = runGuard([
            "hook_event_name": "BeforeTool",
            "tool_name": "replace",
            "tool_input": ["file_path": "Sources/KittermCLI/ScreenState.swift"],
            "cwd": "/repo",
        ])
        XCTAssertEqual(okEdit.code, 0)
        XCTAssertEqual(okEdit.out, ["{}"])
    }

    // MARK: - HooksCommand install & relay

    func testHooksInstallMergesAndIsIdempotent() throws {
        let settingsFile = tempDir.appendingPathComponent("settings.json")
        let initial: [String: Any] = [
            "theme": "Default",
            "hooks": [
                "BeforeTool": [
                    ["matcher": "write_file", "hooks": [["name": "custom", "type": "command", "command": "echo ok"]]]
                ]
            ],
        ]
        try JSONSerialization.data(withJSONObject: initial).write(to: settingsFile)

        var first: [String] = []
        try HooksCommand.run(["install", "--agent", "gemini", "--dir", tempDir.path]) { first.append($0) }
        XCTAssertEqual(first, ["updated \(settingsFile.path)"])

        // Verify custom key and custom hook preserved alongside kitterm relay
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settingsFile)) as? [String: Any])
        XCTAssertEqual(parsed["theme"] as? String, "Default")
        let beforeTool = try XCTUnwrap((parsed["hooks"] as? [String: Any])?["BeforeTool"] as? [[String: Any]])
        XCTAssertEqual(beforeTool.count, 2)

        // Second run is unchanged
        var second: [String] = []
        try HooksCommand.run(["install", "--agent", "gemini", "--dir", tempDir.path]) { second.append($0) }
        XCTAssertEqual(second, ["unchanged \(settingsFile.path)"])
    }

    func testHooksRelayEnforcesRoundGuardAndForwards() throws {
        // Outside kitterm: no-op `{}`
        var out: [String] = []
        let noopCode = try HooksCommand.relay(
            [], input: { Data(#"{"hook_event_name":"BeforeTool"}"#.utf8) },
            sessionID: nil, roundGuardEnabled: false, portProvider: { 3418 },
            post: { _, _, _ in XCTFail("should not post without sessionID"); return nil },
            out: { out.append($0) }
        )
        XCTAssertEqual(noopCode, 0)
        XCTAssertEqual(out, ["{}"])

        // Crew guard enabled: dangerous command exits 2 and skips POST
        var guardErr: [String] = []
        let blocked = try HooksCommand.relay(
            [],
            input: { Data(#"{"hook_event_name":"BeforeTool","tool_name":"run_shell_command","tool_input":{"command":"git push --force origin goal/x"},"cwd":"/repo"}"#.utf8) },
            sessionID: UUID().uuidString, roundGuardEnabled: true, portProvider: { 3418 },
            post: { _, _, _ in XCTFail("blocked command must not post"); return nil },
            out: { _ in }, err: { guardErr.append($0) }
        )
        XCTAssertEqual(blocked, 2)
        XCTAssertFalse(guardErr.isEmpty)

        // Safe hook relays cleanly
        var postedPort: Int?
        var relayOut: [String] = []
        let ok = try HooksCommand.relay(
            [],
            input: { Data(#"{"hook_event_name":"AfterAgent","session_id":"s1","transcript_path":"/tmp/s1.jsonl"}"#.utf8) },
            sessionID: UUID().uuidString, roundGuardEnabled: true, portProvider: { 3418 },
            post: { port, _, _ in postedPort = port; return Data("{}".utf8) },
            out: { relayOut.append($0) }
        )
        XCTAssertEqual(ok, 0)
        XCTAssertEqual(postedPort, 3418)
        XCTAssertEqual(relayOut, ["{}"])
    }

    func testSkillsInstallDefaultsToGeminiDirectory() {
        XCTAssertTrue(SkillsCommand.defaultDirectory.hasSuffix("/.gemini/config/skills"))
        XCTAssertTrue(SkillsCommand.geminiDefaultDirectory.hasSuffix("/.gemini/skills"))
        XCTAssertTrue(SkillsCommand.claudeDefaultDirectory.hasSuffix("/.claude/skills"))
    }
}
