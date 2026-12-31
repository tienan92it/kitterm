import Foundation

/// Shared defaults and flow-control thresholds for kitterm.
/// Numbers inspired by localterm behavior; reimplemented independently.
public enum KittermConstants: Sendable {
    public static let defaultPort: Int = 3418
    public static let defaultHost: String = "127.0.0.1"
    public static let defaultCols: UInt16 = 120
    public static let defaultRows: UInt16 = 32
    public static let defaultShellFallback: String = "/bin/sh"

    public static let termType: String = "xterm-256color"
    public static let colortermValue: String = "truecolor"

    /// macOS `ls` color defaults when the parent environment does not set them.
    public static let clicolorDefault: String = "1"
    public static let lscolorsDefault: String = "exfxcxdxbxegedabagacad"

    public static let maxInputBytes: Int = 64 * 1024
    public static let maxOutputBytes: Int = 1 * 1024 * 1024
    public static let maxTitleLength: Int = 4 * 1024
    public static let maxCols: UInt16 = 1000
    public static let maxRows: UInt16 = 1000
    public static let maxConcurrentSessions: Int = 64

    public static let outputBatchWindowMs: Int = 2
    public static let outputBatchMaxBytes: Int = 64 * 1024

    public static let wsOutboundPauseHighWaterBytes: Int = 4 * 1024 * 1024
    public static let wsOutboundResumeLowWaterBytes: Int = 1 * 1024 * 1024
    public static let wsOutboundDrainPollMs: Int = 50
    public static let wsBackpressureThresholdBytes: Int = 64 * 1024 * 1024

    public static let wsHeartbeatIntervalMs: Int = 20_000
    public static let wsHeartbeatTimeoutMs: Int = 60_000

    /// Detached sessions (transient disconnect: sleep/wake, network blip) are
    /// kept alive this long awaiting reattach, then reaped. Uses a suspending
    /// clock so machine sleep does not consume the window.
    public static let sessionDetachLingerSeconds: Int = 300
    /// Per-session ring of recent output with absolute stream offsets; serves
    /// reattach gap-replay, observer catch-up, and tail replay. Sized to
    /// rebuild a full 10k-line client scrollback with escape overhead.
    public static let sessionLogBytes: Int = 4 * 1024 * 1024
    /// Rolling tail of recent output replayed to newly joining observers.
    public static let sessionObserverReplayMaxBytes: Int = 128 * 1024
    /// Longest OSC 633;E command line carried in a mark frame.
    public static let maxMarkCommandBytes: Int = 2048
    /// Cap on a single command-output response (`/api/.../commands/<n>/output`);
    /// larger output returns its tail so a flood can't serialize megabytes on
    /// the event loop.
    public static let apiCommandOutputMaxBytes: Int = 256 * 1024
    /// Default and cap of `/api/sessions/<id>/output`: the whole ring. In a
    /// long turn Claude Code repaints only the cells that change, so a shorter
    /// tail loses the rows it drew before, such as the status bar.
    public static let apiOutputTailMaxBytes: Int = sessionLogBytes
    /// Paths one stat request may ask about.
    ///
    /// The client asks about a screen of output at a time, and a screen holds a
    /// few dozen path-shaped tokens at most. The cap is what stops a crafted
    /// request turning one call into thousands of filesystem hits.
    public static let maxStatBatch: Int = 128

    /// Shell-integration marks kept per session (FIFO beyond the cap).
    public static let sessionMarkCap: Int = 1000

    public static let serverStopGraceMs: Int = 1_500

    public static let stateDirectoryName: String = ".kitterm"
    public static let pidFileName: String = "pid"
    public static let portFileName: String = "port"
    public static let logFileName: String = "server.log"

    /// How often a run refreshes `last-run.json` to say it is alive
    /// (`LastRun`). It bounds how far the record's `aliveAt` is behind the
    /// moment a killed run actually died, so it is a claim about accuracy,
    /// not a poll anything waits on. One small atomic file write per
    /// interval, off the event loop.
    public static let lastRunRefreshSeconds: Int = 30

    /// Env vars stripped from the PTY child so TUIs don't probe a foreign terminal identity.
    public static let ptyEnvDenylist: Set<String> = [
        "KITTERM_DAEMON_CHILD",
        "TERM_PROGRAM",
        "TERM_PROGRAM_VERSION",
        "TERM_SESSION_ID",
        "ITERM_SESSION_ID",
        "ITERM_PROFILE",
        "KITTY_WINDOW_ID",
        "KITTY_PID",
        "WT_SESSION",
        "WT_PROFILE_ID",
        "GHOSTTY_RESOURCES_DIR",
        "GHOSTTY_BIN_DIR",
        "VSCODE_INJECTION",
        "VSCODE_GIT_IPC_HANDLE",
        "LOCALTERM_DAEMON_CHILD",
    ]

    /// Ceiling on one session's retained output on disk (`--retain-logs`).
    public static let retainedLogBytes = 64 * 1024 * 1024

    /// Long-poll window for `…/commands/<n>/wait` when the caller names none,
    /// and the ceiling it may ask for.
    public static let commandWaitDefaultSeconds = 30
    public static let commandWaitMaxSeconds = 300

    /// How long a `PermissionRequest` hook is held open waiting for a human, and the
    /// ceiling it may ask for. Long enough to reach a phone, short enough that
    /// an agent nobody is watching gives up and asks in its own pane instead of
    /// stalling. The hook's own `timeout` in settings.json must exceed this,
    /// or Claude gives up first and the hold achieves nothing.
    public static let approvalHoldDefaultSeconds = 300
    public static let approvalHoldMaxSeconds = 1800

    /// Ceiling on tool calls waiting on a human at once, and on how much of a
    /// tool's arguments are kept for the approval screen — a Write's contents
    /// run to megabytes and nobody approves from a wall of text.
    public static let approvalCap = 64
    public static let approvalInputChars = 4096

    /// Human-readable session name (`POST/PATCH /api/sessions`), sized for a
    /// task headline, and the free-text note beside it, sized for a status
    /// line plus a link.
    public static let maxSessionNameLength = 128
    public static let maxSessionNoteLength = 4096

    /// The daemon-wide control-plane event ring (`GET /api/events`): how many
    /// recent events it retains, and how many callers may park on it at once
    /// (503 past the ceiling, like command waiters).
    public static let eventLogCapacity = 1024
    public static let eventLogMaxWaiters = 256
    /// Long-poll window for `GET /api/events` when the caller names none, and
    /// its ceiling. The default sits under a typical HTTP client deadline so a
    /// re-poll is cheap. The ceiling is deliberately lower than a command
    /// wait's: this route is daemon-wide and readable by any grade, so a parked
    /// request is the one resource a watch-only caller can tie up, and
    /// `eventLogMaxWaiters × eventWaitMaxSeconds` bounds how long.
    public static let eventWaitDefaultSeconds = 25
    public static let eventWaitMaxSeconds = 60
    /// A `note` an agent posts through `POST /api/sessions/<id>/events`.
    public static let maxEventNoteLength = 2048

    /// Detach window for sessions a program created (they carry labels). An
    /// orchestrator restart must not cost you your in-flight nodes.
    public static let orchestratedSessionLingerSeconds = 3600
    /// Ceiling for `--session-linger`; a day of holding an unattached shell is
    /// already generous.
    public static let maxSessionLingerSeconds = 86_400

    /// Largest file that can be dropped into a session. Sized for what a coding
    /// agent is actually given as context — screenshots, logs, CSVs, a PDF —
    /// not media. The body is buffered before it is written, so this is also
    /// the memory one upload can cost.
    public static let maxDropBytes: Int = 16 * 1024 * 1024
    /// Files one session may hold, so a drop target cannot fill a disk.
    public static let maxDropsPerSession: Int = 100
    public static let maxDropNameLength: Int = 120
    /// Entries returned for one directory. Node_modules should not be able to
    /// turn a listing into a megabyte of JSON.
    public static let maxDirectoryEntries: Int = 1000

    public static let loopbackHosts: Set<String> = [
        "127.0.0.1",
        "localhost",
        "kitterm.localhost",
        "::1",
        "[::1]",
        "0:0:0:0:0:0:0:1",
        "[0:0:0:0:0:0:0:1]",
    ]
}
