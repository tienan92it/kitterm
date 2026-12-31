import Foundation
import KittermDaemon
import KittermProtocol
import XCTest

@testable import KittermCLI

/// The screen of a long turn, read as the MCP bridge reads it, from a
/// scratch daemon in process (`KITTERM_STATE_DIR`, port 0). Claude Code
/// paints its status bar once and then repaints only the cells that change,
/// so the bar can be older than any short tail of the output.
final class LongTurnScreenTests: XCTestCase {
    private var scratch: URL!
    private var server: DaemonServer!
    private var client: MCPHTTPClient!

    override class func setUp() {
        super.setUp()
        // The spawn helper is built beside the test bundle, not on PATH.
        let buildDir = Bundle(for: LongTurnScreenTests.self).bundleURL.deletingLastPathComponent()
        setenv("PATH", buildDir.path + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? ""), 1)
    }

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("kitterm-long-turn-\(UUID().uuidString)", isDirectory: true)
        let stateDir = scratch.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        setenv("KITTERM_STATE_DIR", stateDir.path, 1)
        server = DaemonServer(config: DaemonConfig(port: 0, agentControl: true))
        try server.start()
        client = MCPHTTPClient(port: try XCTUnwrap(server.boundPort))
    }

    override func tearDownWithError() throws {
        try? server?.stop()
        server = nil
        unsetenv("KITTERM_STATE_DIR")
        setenv("SHELL", "/bin/sh", 1)
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    /// A bar painted once, then more counter frames than the 256 KiB this
    /// route gave at most before. `screen_state` reads the bar, and
    /// `read_screen` shows it; an explicit `tail` still cuts it off.
    func testABarPaintedOnceSurvivesALongTurn() throws {
        let bar = "  ⏵⏵ auto mode on · 1 shell · ← 1 agent"
        var bytes = "\u{1b}[?1049h\u{1b}[2J\u{1b}[H⏺ Building.\u{1b}[28;1H❯\u{1b}[31;1H\(bar)"
        var frame = 0
        while bytes.utf8.count < KittermConstants.apiCommandOutputMaxBytes + 64 * 1024 {
            bytes += "\u{1b}[5;1H\u{1b}[2Kcount \(frame)\u{1b}[28;3H"
            frame += 1
        }
        let session = try pane(draws: bytes)

        let state = try ScreenStateReport.read(arguments: ["session": session], client: client).get()
        XCTAssertEqual(state.answer.result.state, .waitingOnOwnJob, state.answer.result.rule)
        XCTAssertEqual(state.answer.result.line, ScreenState.Line(index: 30, text: bar))

        let whole = try readScreen(["session": session])
        XCTAssertEqual(whole.first, "⏺ Building.")
        XCTAssertEqual(whole[4], "count \(frame - 1)")
        XCTAssertEqual(whole.last, bar)

        let short = try readScreen(["session": session, "tail": 4096])
        XCTAssertEqual(short[4], "count \(frame - 1)")
        XCTAssertFalse(short.contains(bar))
    }

    // MARK: - Helpers

    private func readScreen(_ arguments: [String: Any]) throws -> [String] {
        let call = try MCPTools.call(named: "read_screen", arguments: arguments)
        guard case .success(200, let headers, let data) = client.send(call) else {
            XCTFail("no answer")
            return []
        }
        let text = try ScreenReport.text(data: data, headers: headers, options: try XCTUnwrap(call.screen))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        return try XCTUnwrap(object["lines"] as? [String])
    }

    /// A 120 × 32 pane whose shell writes `bytes` and then waits; returns
    /// its id once the daemon holds all of them.
    private func pane(draws bytes: String) throws -> String {
        let screen = scratch.appendingPathComponent("screen").path
        try bytes.write(toFile: screen, atomically: true, encoding: .utf8)
        let shell = scratch.appendingPathComponent("drawing-shell").path
        try "#!/bin/sh\ncat '\(screen)'\nexec cat > /dev/null\n"
            .write(toFile: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell)
        setenv("SHELL", shell, 1)

        let spawn = try MCPTools.call(named: "spawn_session", arguments: ["cwd": scratch.path, "cols": 120, "rows": 32])
        guard case .success(201, _, let data) = client.send(spawn),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["id"] as? String
        else {
            XCTFail("no pane")
            return ""
        }
        let probe = try MCPTools.call(named: "read_screen", arguments: ["session": id, "tail": 1])
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if case .success(200, let headers, _) = client.send(probe),
               let head = ScreenReport.header("x-kitterm-head", in: headers).flatMap({ Int($0) }),
               head >= bytes.utf8.count { return id }
            usleep(50_000)
        }
        XCTFail("the pane did not draw its \(bytes.utf8.count) bytes in 20 s")
        return id
    }
}
