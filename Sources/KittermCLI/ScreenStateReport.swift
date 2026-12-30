import Foundation
import KittermScreen

/// Turns the `GET …/output` response and the session row's
/// `foregroundProgram` into the `screen_state` tool result: `ScreenState`'s
/// answer, as JSON a foreman reads. Renders the same bytes at the same size
/// as `ScreenReport` (ADR 0001: the bridge renders, the daemon never does),
/// then hands the lines and the cursor to the pure rules.
enum ScreenStateReport {
    /// The tool's answer with what made it: the JSON text that goes out,
    /// the rules' result, and the rendered lines and size the rules read,
    /// so the bridge can capture an `unknown` screen without a second
    /// render (`ScreenStateCapture`).
    struct Answer {
        let text: String
        let result: ScreenState.Result
        let lines: [String]
        let cols: Int
        let rows: Int
    }

    /// One read of a pane: the answer and the `foregroundProgram` it used.
    struct Reading {
        let answer: Answer
        let foregroundProgram: String?
    }

    /// Why `read` gave no answer.
    enum ReadFailure: Error, Equatable {
        /// The arguments name no session; the reason, when the tool gave one.
        case badArguments(String?)
        /// The daemon answered outside 2xx, with this body.
        case status(Int, String)
        case unreachable(String)
        /// The output route gave no pane size (an old daemon).
        case missingSize
    }

    /// The whole read behind `screen_state`: the session row first, for
    /// `foregroundProgram`, then the output route `read_screen` reads, then
    /// the rules. Two requests to the daemon, and no other I/O. The MCP
    /// bridge and `kitterm foreman start` both read a pane with it.
    static func read(arguments: [String: Any], client: MCPHTTPClient, timeout: TimeInterval = 320)
        -> Result<Reading, ReadFailure>
    {
        let sessionCall: MCPTools.Call
        let screenCall: MCPTools.Call
        do {
            sessionCall = try MCPTools.call(named: "get_session", arguments: arguments)
            screenCall = try MCPTools.call(named: "screen_state", arguments: arguments)
        } catch let MCPTools.ToolError.badArguments(reason) {
            return .failure(.badArguments(reason))
        } catch {
            return .failure(.badArguments(nil))
        }

        let foregroundProgram: String?
        switch client.send(sessionCall, timeout: timeout) {
        case .success(let status, _, let data):
            guard (200..<300).contains(status) else {
                return .failure(.status(status, String(decoding: data, as: UTF8.self)))
            }
            let row = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            foregroundProgram = row?["foregroundProgram"] as? String
        case .failure(let reason):
            return .failure(.unreachable(reason))
        }

        let options = screenCall.screen ?? MCPTools.ScreenOptions(styles: true)
        switch client.send(screenCall, timeout: timeout) {
        case .success(let status, let headers, let data):
            guard (200..<300).contains(status) else {
                return .failure(.status(status, String(decoding: data, as: UTF8.self)))
            }
            guard let answer = try? answer(
                data: data, headers: headers, options: options, foregroundProgram: foregroundProgram
            ) else {
                return .failure(.missingSize)
            }
            return .success(Reading(answer: answer, foregroundProgram: foregroundProgram))
        case .failure(let reason):
            return .failure(.unreachable(reason))
        }
    }

    static func text(
        data: Data,
        headers: [String: String],
        options: MCPTools.ScreenOptions,
        foregroundProgram: String?
    ) throws -> String {
        try answer(data: data, headers: headers, options: options, foregroundProgram: foregroundProgram).text
    }

    static func answer(
        data: Data,
        headers: [String: String],
        options: MCPTools.ScreenOptions,
        foregroundProgram: String?
    ) throws -> Answer {
        guard let cols = options.cols ?? ScreenReport.header("x-kitterm-cols", in: headers).flatMap({ Int($0) }),
              let rows = options.rows ?? ScreenReport.header("x-kitterm-rows", in: headers).flatMap({ Int($0) })
        else {
            throw ScreenReport.Failure.missingSize
        }
        let start = ScreenReport.header("x-kitterm-start", in: headers).flatMap { UInt64($0) } ?? 0
        let screen = ScreenRenderer.render(data, cols: cols, rows: rows, streamStart: start)
        // Styles on, always: the prompt-empty rule reads the `{dim}…{/dim}`
        // ghost suggestion, which plain text would show as ordinary typed text.
        let lines = screen.lines(styles: true)
        let cursor = ScreenState.Cursor(row: screen.cursorRow, col: screen.cursorCol, visible: screen.cursorVisible)
        let result = ScreenState.evaluate(lines: lines, cursor: cursor, foregroundProgram: foregroundProgram)

        var payload: [String: Any] = [
            "ok": true,
            "state": result.state.rawValue,
            "rule": result.rule,
            "line": result.line.map { ["index": $0.index, "text": $0.text] as [String: Any] } ?? NSNull(),
        ]
        if let version = claudeCodeVersion(in: lines) {
            payload["claudeCodeVersion"] = version
        }
        let json = try JSONSerialization.data(
            withJSONObject: payload, options: [.withoutEscapingSlashes, .sortedKeys]
        )
        return Answer(
            text: String(decoding: json, as: UTF8.self),
            result: result, lines: lines, cols: cols, rows: rows
        )
    }

    private static let versionPattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: "Claude Code v([0-9]+\\.[0-9]+\\.[0-9]+)")
    }()

    /// Claude Code's startup banner names its own version; absent once the
    /// banner scrolls out of the rendered tail, which is most of the time —
    /// 7 of the 11 `screen-state` fixtures carry no banner at all.
    private static func claudeCodeVersion(in lines: [String]) -> String? {
        for line in lines {
            let whole = NSRange(line.startIndex..., in: line)
            guard let match = versionPattern.firstMatch(in: line, range: whole),
                  let range = Range(match.range(at: 1), in: line)
            else { continue }
            return String(line[range])
        }
        return nil
    }
}
