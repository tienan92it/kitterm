import Foundation

/// What a coding agent last reported about itself through a Claude Code hook.
/// Timestamped evidence, not a state machine: the daemon records what the hook
/// said and when, and `MergedSessionState` weighs it against the shell marks
/// at read time. A session with no hooks records nothing and keeps exactly the
/// mark-only behaviour.
///
/// Stored on the `PtySession` itself (beside `name` and `lastOutputAt`), so
/// its lifetime is the session's: reaped with it, never evicted from a shared
/// table while the session is still alive.
public enum AgentReport: String, Sendable {
    /// A `PreToolUse` event — the agent is doing something. This is the edge
    /// that clears a stale `needs-input` once the human has answered and the
    /// agent runs its next tool.
    case working
    /// A `Notification` event — the agent wants the human (a permission
    /// prompt, or "waiting for your input").
    case needsInput = "needs-input"
    /// A `Stop` event — the agent finished its turn.
    case completed
}

public struct AgentStatus: Sendable, Equatable {
    public let report: AgentReport
    /// The `message` the hook carried, if any (the text a human reads).
    public let message: String?
    public let at: Date
    /// How many background jobs of its own the agent left running when its
    /// turn ended: the `running` entries of the `Stop` payload's
    /// `background_tasks`. Enforced by `init` to be non-negative on
    /// `completed` reports and zero on every other report. The count is a
    /// detail of the report and never changes the state.
    public let ownJobs: Int

    public init(report: AgentReport, message: String?, at: Date = Date(), ownJobs: Int = 0) {
        self.report = report
        self.message = message
        self.at = at
        self.ownJobs = report == .completed ? max(0, ownJobs) : 0
    }

    /// The agent ended its turn with a job of its own still running. The
    /// idle notice that follows such a turn is not a request for the human.
    public var endedWithOwnJob: Bool { ownJobs > 0 }

    /// The count of running background jobs a `Stop` payload names.
    ///
    /// Claude Code 2.1.330 sends `background_tasks`, one object per job with
    /// a `type` (`shell` and `monitor` are the two measured) and a `status`.
    /// Only `status` is read: an entry counts when it is `running`, whatever
    /// its type, so a new type of job is still a job. A payload with no such
    /// field (an older Claude Code, or a later layout) counts zero.
    public static func runningJobs(in event: [String: Any]?) -> Int {
        guard let tasks = event?["background_tasks"] as? [Any] else { return 0 }
        return tasks.count { ($0 as? [String: Any])?["status"] as? String == "running" }
    }

    /// Whether a `Notification` payload is Claude Code's idle notice
    /// ("Claude is waiting for your input", about 60 s after a turn ends),
    /// by its `notification_type`. A permission notice, a question, and a
    /// payload with no type are not.
    public static func isIdleNotice(_ event: [String: Any]?) -> Bool {
        event?["notification_type"] as? String == "idle_prompt"
    }
}

/// The join between a kitterm session and the Claude Code session that ran in
/// it: the `session_id` and `transcript_path` every hook payload carries.
/// Kept so a later reader can open the transcript's `cost-state` line and
/// bill the session; the daemon itself never opens the transcript.
///
/// Recorded from every hook, whichever arrives first (`PreToolUse` or
/// `Notification` in practice), and the latest wins: a session that runs
/// `claude` twice names the second run. `transcriptPath` is kept as the hook
/// gave it — absolute, under `~/.claude/projects/` — because the archive's
/// `cwd` and `shell` are already absolute paths on this machine, and a reader
/// opens it without expanding anything. It is a path, not the file: the
/// transcript can be deleted after the fact, and nothing here copies it.
public struct AgentJoin: Sendable, Equatable {
    /// Claude Code's own session id (the transcript's file name, and the
    /// `sessionId` on every line inside it).
    public let sessionID: String
    /// Where Claude Code writes that session's transcript, as given.
    public let transcriptPath: String

    public init(sessionID: String, transcriptPath: String) {
        self.sessionID = sessionID
        self.transcriptPath = transcriptPath
    }

    /// Bounds on what a hook may hand over. A payload is already capped as a
    /// whole; these keep one field from being most of it.
    public static let maxSessionIDLength = 128
    public static let maxTranscriptPathLength = 4096

    /// The join a hook payload carries, or nil when either field is missing,
    /// empty, or over its bound. Both fields or neither: a session id with
    /// no path cannot be billed and a path with no id cannot be named.
    ///
    /// Accepts both snake_case (`session_id`, `transcript_path` from Claude Code
    /// and Gemini CLI) and camelCase (`conversationId`, `transcriptPath` from
    /// Antigravity CLI), expanding a leading `~/` on `transcriptPath`.
    public static func parse(_ event: [String: Any]?) -> AgentJoin? {
        guard let sessionID = (event?["session_id"] as? String) ?? (event?["conversationId"] as? String),
              let rawPath = (event?["transcript_path"] as? String) ?? (event?["transcriptPath"] as? String),
              !sessionID.isEmpty, sessionID.count <= maxSessionIDLength,
              !rawPath.isEmpty
        else { return nil }
        let path: String
        if rawPath.hasPrefix("~/") {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            path = home + String(rawPath.dropFirst(1))
        } else {
            path = rawPath
        }
        guard path.count <= maxTranscriptPathLength else { return nil }
        return AgentJoin(sessionID: sessionID, transcriptPath: path)
    }

    /// The `cwd` a hook payload carries: where the Claude Code session that
    /// sent it works. Nil when the field is missing, not absolute, or over
    /// the path bound; a hook with no usable `cwd` cannot be judged a
    /// stranger (`PtySession.admitAgentJoin`).
    public static func hookCwd(_ event: [String: Any]?) -> String? {
        guard let cwd = event?["cwd"] as? String,
              cwd.hasPrefix("/"), cwd.count <= maxTranscriptPathLength
        else { return nil }
        return cwd
    }
}

/// What a pane does with the join a hook carried (`PtySession.admitAgentJoin`).
public enum AgentJoinAdmission: Sendable, Equatable {
    /// The hook is the pane's own: the join is recorded and the hook counts.
    case accepted
    /// The hook is a stranger's: a process that inherited this pane's
    /// `KITTERM_SESSION_ID` hosts a conversation from another project. The
    /// pane keeps its join and its status. `first` is true the first time
    /// the pane refuses that Claude Code session, so the feed hears one
    /// `agent.join-mismatch` per stranger and not one per hook.
    case refused(first: Bool)
}
