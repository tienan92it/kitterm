import Foundation

/// Pure rules over a rendered screen (`read_screen`'s `lines` and `cursor`)
/// plus the session's `foregroundProgram`, answering what a crew pane shows
/// — issue #171's eight states, with no I/O and no invented probability.
///
/// Check order, and why: a dialog can sit over a screen that otherwise looks
/// like a normal prompt — `trust-dialog-1` and the permission-dialog
/// fixtures both put "❯" on an unrelated row as a menu marker, not the
/// input box — so the two dialogs are checked first. A turn in progress
/// leaves the prompt row itself looking exactly like an empty prompt
/// (`working-1`, `working-2`, and `waiting-on-own-job-1` all show a bare
/// "❯" at the cursor), so `working` and `waiting-on-own-job` are checked
/// next, before anything looks at the cursor row. `agent-exited` is checked
/// before the prompt states, not after: many shells (Starship,
/// Powerlevel10k, pure) draw their own prompt with "❯", so once `claude`
/// has exited a shell's own prompt can look exactly like an empty Claude
/// Code prompt, and a foreman reading it as `prompt-empty` would type into
/// a bare shell. `agent-exited` needs no screen marker, only the absence of
/// `claude` from `foregroundProgram`, so it answers as soon as no dialog or
/// working marker matched; the prompt states run last, once the program is
/// known to be `claude`, and `unknown` is the final fallback.
enum ScreenState {
    enum Value: String, Equatable {
        case promptEmpty = "prompt-empty"
        case promptHasText = "prompt-has-text"
        case working
        case waitingOnOwnJob = "waiting-on-own-job"
        case trustDialog = "trust-dialog"
        case permissionDialog = "permission-dialog"
        case agentExited = "agent-exited"
        case unknown
    }

    /// The row a rule matched: `index` is the position in `lines`.
    struct Line: Equatable {
        let index: Int
        let text: String
    }

    struct Cursor: Equatable {
        let row: Int
        let col: Int
        let visible: Bool
    }

    struct Result: Equatable {
        let state: Value
        /// Names the rule that matched, for a foreman reading the answer and
        /// for a test pinning it. `"unknown: no rule matched"` when nothing did.
        let rule: String
        let line: Line?
    }

    static func evaluate(lines: [String], cursor: Cursor, foregroundProgram: String?) -> Result {
        if let hit = firstMatch(dialogRules, in: lines) {
            return Result(state: hit.rule.state, rule: hit.rule.name, line: hit.line)
        }
        if let hit = firstMatch(workingRules, in: lines) {
            return Result(state: hit.rule.state, rule: hit.rule.name, line: hit.line)
        }
        if programIsClaude(foregroundProgram), let line = liveSpinnerLine(lines: lines, cursor: cursor) {
            return Result(state: .working, rule: Self.liveSpinnerRuleName, line: line)
        }
        if programIsAgy(foregroundProgram), let hit = firstMatch(agyWorkingRules, in: lines) {
            return Result(state: hit.rule.state, rule: hit.rule.name, line: hit.line)
        }
        if let hit = firstMatch(ownJobRules, in: lines) {
            return Result(state: hit.rule.state, rule: hit.rule.name, line: hit.line)
        }
        if !programIsAgent(foregroundProgram) {
            let line = lines.indices.contains(cursor.row) ? Line(index: cursor.row, text: lines[cursor.row]) : nil
            return Result(state: .agentExited, rule: Self.agentExitedRuleName, line: line)
        }
        if let result = promptResult(lines: lines, cursor: cursor, foregroundProgram: foregroundProgram) {
            return result
        }
        return Result(state: .unknown, rule: "unknown: no rule matched", line: nil)
    }

    // MARK: - dialogs, working, waiting-on-own-job

    private struct Rule: Sendable {
        let state: Value
        let name: String
        let test: @Sendable (String) -> Bool
    }

    /// `trust-dialog-1`: "No, exit" sits selected above "Yes, I trust this
    /// folder", so the match is the trust sentence, not the selection.
    private static let dialogRules: [Rule] = [
        Rule(
            state: .trustDialog,
            name: "trust-dialog: \"Yes, I trust this folder\"",
            test: { $0.contains("Yes, I trust this folder") }
        ),
        Rule(
            state: .trustDialog,
            name: "trust-dialog: Gemini CLI \"Trust folder (\"",
            test: { $0.contains("Trust folder (") || $0.contains("Do you trust this folder") }
        ),
        Rule(
            state: .trustDialog,
            name: "trust-dialog: Antigravity \"trust this workspace\"",
            test: { $0.contains("trust this workspace") || $0.contains("Trust this workspace") || $0.contains("Do you trust the files in this folder") }
        ),
        Rule(
            state: .permissionDialog,
            name: "permission-dialog: \"Do you want to proceed\"",
            test: { $0.contains("Do you want to proceed") }
        ),
        Rule(
            state: .permissionDialog,
            name: "permission-dialog: Gemini CLI \"Allow once\"",
            test: { $0.contains("Allow once") || $0.contains("Allow for this session") }
        ),
        Rule(
            state: .permissionDialog,
            name: "permission-dialog: Antigravity tool confirmation",
            test: { $0.contains("Allow this tool") || $0.contains("Confirm tool") || $0.contains("Always Allow") }
        ),
    ]

    /// `working-1` and `working-2`: Claude Code 2.1.292 never printed "esc to
    /// interrupt" (round 1's reflection), so a turn in progress is read from
    /// its own two shapes instead — a spinner line ("Boogieing… (7s · ↓ 186
    /// tokens)", "Churning… (2s · thinking)") and a `⏺` tool call still
    /// counting ("Waiting for 6 seconds · 4s"). Both carry a live elapsed
    /// count; a finished line reads "done" or ends in a period instead.
    /// `prompt-empty-2`: a background agent's notice "⏺ Agent \"…\" finished
    /// · 23s" also ends in a count, so a line with "finished ·" is not a
    /// running tool call.
    private static let workingRules: [Rule] = [
        Rule(
            state: .working,
            name: "working: a spinner line, an elapsed count after \"…\"",
            test: { matches(spinnerPattern, $0) }
        ),
        Rule(
            state: .working,
            name: "working: a \"⏺\" tool call still counting",
            test: { matches(pendingToolCallPattern, $0) && !$0.contains(" finished · ") }
        ),
        Rule(
            state: .working,
            name: "working: Gemini CLI \"(esc to cancel, …)\"",
            test: { matches(geminiWorkingPattern, $0) }
        ),
    ]

    private static let liveSpinnerRuleName = "working: a spinner line above the input box"

    /// `working-3` and `working-4` (2.1.358): the spinner line has no elapsed
    /// count in the first seconds of a turn ("✳ Considering…"), and a running
    /// hook's text comes before the count. With no count to prove the line is
    /// live, its place does: it is the last line above the cursor that starts
    /// in the first column, less the box's own "─" and "❯" rows. Text that
    /// quotes a spinner line is indented or sits above a later "⏺" or "✻"
    /// line. An agent that exited can leave its spinner line behind, so the
    /// caller asks for `claude` in the foreground.
    private static func liveSpinnerLine(lines: [String], cursor: Cursor) -> Line? {
        let above = lines.prefix(max(0, cursor.row))
        guard let index = above.lastIndex(where: { line in
            guard let first = line.first else { return false }
            return !first.isWhitespace && first != "─" && first != "❯"
        }), matches(liveSpinnerPattern, lines[index]) else { return nil }
        return Line(index: index, text: lines[index])
    }

    /// Antigravity CLI working indicators, checked only when `agy` holds the
    /// foreground so Claude Code's "Esc to cancel" footer never false-matches.
    private static let agyWorkingRules: [Rule] = [
        Rule(
            state: .working,
            name: "working: Antigravity \"esc to interrupt/cancel\"",
            test: { matches(agyWorkingPattern, $0) }
        ),
    ]

    /// `waiting-on-own-job-1`: the status bar prints "· 1 shell · ← 2
    /// agents" once a background job outlives the turn. The same screen's
    /// scrollback also carries "· done 12:54 PM · 1 shell still running" —
    /// and so does `unknown-1`, `unknown-2`, and `permission-dialog-1`,
    /// none of which are waiting on their own job — so the rule requires a
    /// "·" on both sides of the count, the status bar's own shape, not the
    /// looser "shell still running" sentence that a finished turn leaves
    /// behind in scrollback. `waiting-on-own-job-2` (2.1.322): the bar names
    /// a monitor too, in the same segment, "· 1 shell, 1 monitor ·", so the
    /// segment is one or more counts of shells or monitors. "← 1 agent" is
    /// not a count of this kind: that screen shows it with no agent running.
    private static let ownJobRules: [Rule] = [
        Rule(
            state: .waitingOnOwnJob,
            name: "waiting-on-own-job: the shell count in the status bar",
            test: { matches(ownJobPattern, $0) }
        ),
        Rule(
            state: .waitingOnOwnJob,
            name: "waiting-on-own-job: Gemini CLI background shell count",
            test: { matches(geminiOwnJobPattern, $0) }
        ),
        Rule(
            state: .waitingOnOwnJob,
            name: "waiting-on-own-job: Antigravity background task count",
            test: { matches(agyOwnJobPattern, $0) }
        ),
    ]

    private static func firstMatch(_ rules: [Rule], in lines: [String]) -> (rule: Rule, line: Line)? {
        for (index, text) in lines.enumerated() {
            for rule in rules where rule.test(text) {
                return (rule, Line(index: index, text: text))
            }
        }
        return nil
    }

    private static let spinnerPattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: "…\\s?\\(\\d+s")
    }()
    /// No "·" before the "…": a finished line cut at the pane's edge,
    /// "✻ Baked for 12s · done 10:5…", is not a spinner line.
    private static let liveSpinnerPattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: "^[·✢✳✶✻✽*] [^·…]+…")
    }()
    private static let pendingToolCallPattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: "^⏺\\s.*\\d+s$")
    }()
    private static let ownJobPattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: "·\\s*\\d+\\s+(shells?|monitors?)(,\\s*\\d+\\s+(shells?|monitors?))*\\s*·")
    }()
    private static let geminiWorkingPattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: "\\(esc to cancel,\\s*\\d")
    }()
    private static let agyWorkingPattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: "(?i)\\b(?:press\\s+)?esc\\s+to\\s+(?:interrupt|cancel)\\b")
    }()
    private static let geminiOwnJobPattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: "\\b\\d+\\s+background\\s+shells?\\b")
    }()
    private static let agyOwnJobPattern: NSRegularExpression = {
        try! NSRegularExpression(pattern: "\\b\\d+\\s+background\\s+(?:tasks?|commands?)\\b")
    }()

    private static func matches(_ pattern: NSRegularExpression, _ line: String) -> Bool {
        let whole = NSRange(line.startIndex..., in: line)
        return pattern.firstMatch(in: line, range: whole) != nil
    }

    // MARK: - the prompt states

    /// `prompt-empty-1` and `prompt-has-text-1`: issue #171 names the marker
    /// as "❯ on the cursor row", so only the cursor's own row counts — a "❯"
    /// elsewhere is a dialog's selection arrow or an earlier turn's own
    /// message, both already resolved above. A `{dim}…{/dim}` run filling
    /// the whole remainder is Claude Code's ghost suggestion, not typed
    /// text, and reads as empty, as `read_screen`'s own styling intends.
    private static func promptResult(lines: [String], cursor: Cursor, foregroundProgram: String?) -> Result? {
        guard lines.indices.contains(cursor.row) else { return nil }
        let rawLine = lines[cursor.row]
        if let remainder = promptRemainder(of: rawLine) {
            let line = Line(index: cursor.row, text: rawLine)
            if remainder.isEmpty || isDimPlaceholder(remainder) {
                return Result(
                    state: .promptEmpty,
                    rule: "prompt-empty: \"❯\" at the cursor, empty or a dim placeholder",
                    line: line
                )
            }
            return Result(
                state: .promptHasText,
                rule: "prompt-has-text: \"❯\" at the cursor with typed text",
                line: line
            )
        }
        if (programIsGemini(foregroundProgram) || programIsAgy(foregroundProgram)),
           let remainder = geminiPromptRemainder(of: rawLine) {
            let line = Line(index: cursor.row, text: rawLine)
            let trimmed = remainder.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || isDimPlaceholder(trimmed) || isGeminiPlaceholder(trimmed) {
                return Result(
                    state: .promptEmpty,
                    rule: "prompt-empty: Gemini CLI \">\" at the cursor, empty or placeholder",
                    line: line
                )
            }
            return Result(
                state: .promptHasText,
                rule: "prompt-has-text: Gemini CLI \">\" at the cursor with typed text",
                line: line
            )
        }
        return nil
    }

    /// Nil when the row is not a prompt row at all (no leading "❯"); the
    /// text after "❯" and the one space that follows it otherwise, which is
    /// empty for a bare "❯".
    private static func promptRemainder(of line: String) -> String? {
        guard line.hasPrefix("❯") else { return nil }
        var rest = line.dropFirst()
        if rest.hasPrefix(" ") { rest = rest.dropFirst() }
        return String(rest)
    }

    /// Gemini CLI draws its input box with `> ` (optionally inside a box
    /// border `│ > ... │`). Strip an optional leading/trailing box border
    /// before checking for `>`.
    private static func geminiPromptRemainder(of line: String) -> String? {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("│") {
            trimmed = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        if trimmed.hasSuffix("│") {
            trimmed = String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces)
        }
        guard trimmed.hasPrefix(">") else { return nil }
        var rest = trimmed.dropFirst()
        if rest.hasPrefix(" ") { rest = rest.dropFirst() }
        return String(rest)
    }

    private static func isDimPlaceholder(_ remainder: String) -> Bool {
        remainder.hasPrefix("{dim}") && remainder.hasSuffix("{/dim}")
    }

    private static func isGeminiPlaceholder(_ remainder: String) -> Bool {
        remainder.hasPrefix("Type your message")
            || remainder.hasPrefix("{dim}Type your message")
            || remainder.hasPrefix("Ask anything")
            || remainder.hasPrefix("{dim}Ask anything")
    }

    // MARK: - agent-exited

    private static let agentExitedRuleName = "agent-exited: no claude in foregroundProgram"

    private static func programIsAgent(_ foregroundProgram: String?) -> Bool {
        programIsClaude(foregroundProgram) || programIsGemini(foregroundProgram) || programIsAgy(foregroundProgram)
    }

    private static func programIsClaude(_ foregroundProgram: String?) -> Bool {
        guard let foregroundProgram else { return false }
        return foregroundProgram.lowercased().contains("claude")
    }

    private static func programIsGemini(_ foregroundProgram: String?) -> Bool {
        guard let foregroundProgram else { return false }
        return foregroundProgram.lowercased().contains("gemini")
    }

    private static func programIsAgy(_ foregroundProgram: String?) -> Bool {
        guard let foregroundProgram else { return false }
        let lower = foregroundProgram.lowercased()
        return lower == "agy" || lower.hasSuffix("/agy") || lower.contains("antigravity")
    }
}
