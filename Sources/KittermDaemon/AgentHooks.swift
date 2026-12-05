import Foundation
import KittermProtocol

/// The Claude Code hook configuration that points an agent at this daemon.
///
/// Four events, for four different jobs:
///
/// - `PermissionRequest` blocks. It fires only when Claude would show the
///   human a permission dialog, and the daemon holds the response until a
///   human decides — which is what lets that dialog be answered from a phone
///   instead of only from the keyboard the agent happens to be running on. An
///   auto-allowed tool never fires it, so nothing that would not have asked is
///   slowed down. (`PreToolUse` used to be the held hook; it fires for *every*
///   tool call, allowed or not, which made an always-on hook unusable — every
///   Read and Edit in a pane waited up to five minutes.)
/// - `PreToolUse` does not block. It is the `working` edge: the agent is about
///   to run a tool, which clears a stale "needs input". Answered `{}` at once.
/// - `Notification` does not block; it is how "the agent needs you" reaches the
///   fleet view at all. Claude discards this hook's output by design.
/// - `Stop` does not block either; it marks the agent's turn finished, which
///   is the `completed` edge in the fleet view. Answered `{}` at once — we
///   never hold a Stop, we only note it.
///
/// Verified against Claude Code 2.1.260: `PermissionRequest` honours a JSON
/// `hookSpecificOutput.decision {behavior, message}` in an interactive session,
/// and never fires in `claude -p`, which refuses instead of asking — so a
/// non-interactive crew needs `--dangerously-skip-permissions` or
/// `--allowedTools`, not a hold.
///
/// The URL is always loopback: the agent runs on the same machine as the daemon
/// serving it, so no token is involved even when that daemon is reachable from a
/// tailnet. `$KITTERM_SESSION_ID` is exported into every pane the daemon spawns,
/// and `allowedEnvVars` is what permits a header to read it — a hook config is
/// static and cannot look up which pane it is running in.
public enum AgentHooks {
    /// Claude's own timeout must outlast the daemon's hold, or Claude gives up
    /// first and the hold achieves nothing.
    static var hookTimeoutSeconds: Int { KittermConstants.approvalHoldDefaultSeconds + 30 }

    public static func settingsJSON(port: Int = KittermConstants.defaultPort) -> String {
        let entry: [String: Any] = [
            "type": "http",
            "url": "http://127.0.0.1:\(port)/api/hooks",
            "headers": ["X-Kitterm-Session": "$KITTERM_SESSION_ID"],
            "allowedEnvVars": ["KITTERM_SESSION_ID"],
            "timeout": hookTimeoutSeconds,
        ]
        let settings: [String: Any] = [
            "hooks": [
                "PermissionRequest": [["hooks": [entry]]],
                "PreToolUse": [["hooks": [entry]]],
                "Notification": [["hooks": [entry]]],
                "Stop": [["hooks": [entry]]],
            ]
        ]
        let data = try? JSONSerialization.data(
            withJSONObject: settings,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// The Gemini CLI hook configuration (`~/.gemini/settings.json`).
    ///
    /// Gemini CLI (0.71+) only supports `"type": "command"` hooks, so each
    /// lifecycle event runs `kitterm hooks relay`, which reads the hook JSON
    /// on stdin, looks up the daemon port from `~/.kitterm/port` and
    /// `$KITTERM_SESSION_ID` from the environment, POSTs to `/api/hooks`, and
    /// prints `{}` to stdout. Running outside kitterm is a no-op (`{}`).
    public static func geminiHookEntries() -> [String: [[String: Any]]] {
        let commandHook: [String: Any] = [
            "name": "kitterm",
            "type": "command",
            "command": "kitterm hooks relay",
            "timeout": 10_000,
        ]
        let matcherGroup: [[String: Any]] = [
            [
                "matcher": "*",
                "hooks": [commandHook],
            ]
        ]
        return [
            "SessionStart": matcherGroup,
            "BeforeAgent": matcherGroup,
            "BeforeTool": matcherGroup,
            "Notification": matcherGroup,
            "AfterAgent": matcherGroup,
        ]
    }

    public static func geminiSettingsJSON() -> String {
        let settings: [String: Any] = [
            "hooksConfig": [
                "enabled": true,
            ],
            "hooks": geminiHookEntries(),
        ]
        let data = try? JSONSerialization.data(
            withJSONObject: settings,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// The Antigravity CLI (`agy`) hook group installed under `"kitterm"` in
    /// `~/.gemini/config/hooks.json`.
    ///
    /// Antigravity hooks run `"type": "command"` handlers with camelCase JSON
    /// on stdin and require `"decision"` on stdout for `PreToolUse` and `Stop`.
    /// `kitterm hooks relay` enforces `RoundGuard` when `KITTERM_ROUND_GUARD=1`,
    /// posts lifecycle state to `/api/hooks` when inside a kitterm pane, and
    /// prints the required Antigravity decision JSON (`{"decision":"allow"}`
    /// or `{"decision":"deny","reason":...}`).
    public static func agyHookGroup() -> [String: Any] {
        let handler: [String: Any] = [
            "type": "command",
            "command": "kitterm hooks relay",
            "timeout": 10,
        ]
        let plain: [[String: Any]] = [["hooks": [handler]]]
        let wildcard: [[String: Any]] = [["matcher": "*", "hooks": [handler]]]
        return [
            "SessionStart": plain,
            "PreInvocation": plain,
            "PreToolUse": wildcard,
            "Stop": plain,
        ]
    }

    public static func agyHooksJSON() -> String {
        let root: [String: Any] = ["kitterm": agyHookGroup()]
        let data = try? JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
