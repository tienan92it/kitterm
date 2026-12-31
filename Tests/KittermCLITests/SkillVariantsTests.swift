import Foundation
import XCTest

@testable import KittermCLI

/// One source per skill renders a variant per agent (`foreman-consistency`,
/// completion conditions 1 and 2). A variant starts its own agent with its
/// own guard and names no model; no start command of another agent reaches
/// it.
final class SkillVariantsTests: XCTestCase {
    /// What only one agent's variant may hold.
    private struct Facts {
        /// The typed crew start, up to the model id.
        let startPrefix: String
        /// What follows the model id in a typed start: the agent's guard.
        let startSuffix: String
        /// A flag, a path or a dialog text that belongs to this agent alone.
        let own: [String]
    }

    private static let facts: [SkillAgent: Facts] = [
        .agy: Facts(
            startPrefix: "KITTERM_ROUND_GUARD=1 agy --model ",
            startSuffix: " --mode auto",
            own: [
                "agy --model", "`agy`", "--mode auto", "trust this workspace", "Always Allow",
                "`run_command`", "WaitMsBeforeAsync",
            ]
        ),
        .gemini: Facts(
            startPrefix: "KITTERM_ROUND_GUARD=1 gemini --model ",
            startSuffix: " --skip-trust --policy ~/.gemini/skills/foreman-loop/crew-policy.toml",
            own: [
                "gemini --model", "`gemini`", "--skip-trust", "--policy", "crew-policy.toml",
                "Trust folder (<dir>)", "Allow for this session", "Type your message",
            ]
        ),
        .claude: Facts(
            // Quoted: zsh reads an ending such as `[1m]` as a glob.
            startPrefix: "claude --model '",
            startSuffix: "' --settings ~/.claude/skills/foreman-loop/crew-settings.json",
            own: [
                "claude --model", "--settings", "crew-settings.json",
                "Is this a project you created or one you trust?", "Do you want to proceed?",
                "autoContinueAtUsageLimit", "ToolSearch", "move the mark to `Yes, I trust this folder`",
                "confirm `❯` sits",
            ]
        ),
    ]

    private static func variants(_ agent: SkillAgent) throws -> [(name: String, text: String)] {
        try ForemanSkills.files.map { ($0.name, try ForemanSkills.render($0.contents, for: agent)) }
    }

    /// Every typed start: the quoted value of `input=` or `text=` that runs an agent.
    private static func typedStarts(in text: String) throws -> [String] {
        try NSRegularExpression(pattern: #"(?:input|text)="([^"]*\b(?:agy|gemini|claude) --model [^"]*)""#)
            .matches(in: text, range: NSRange(text.startIndex..., in: text))
            .map { String(text[Range($0.range(at: 1), in: text)!]) }
    }

    // MARK: - The renderer

    func testRenderKeepsOnlyTheNamedAgentsText() throws {
        let source = "a {{agy}}one{{gemini,claude}}two{{all}} b\n{{claude}}  line\n{{all}}end\n"
        XCTAssertEqual(try ForemanSkills.render(source, for: .agy), "a one b\nend\n")
        XCTAssertEqual(try ForemanSkills.render(source, for: .gemini), "a two b\nend\n")
        XCTAssertEqual(try ForemanSkills.render(source, for: .claude), "a two b\n  line\nend\n")
        XCTAssertEqual(try ForemanSkills.render("no marker\n", for: .agy), "no marker\n")
    }

    /// A misspelt marker fails loudly; it does not drop its text from every variant.
    func testRenderRefusesAnUnknownMarker() {
        for agent in SkillAgent.allCases {
            XCTAssertThrowsError(try ForemanSkills.render("a {{cluade}}x{{all}} b", for: agent)) {
                XCTAssertEqual($0 as? SkillRenderError, .unknownMarker("cluade"))
            }
            XCTAssertThrowsError(try ForemanSkills.render("{{agy,}}x{{all}}", for: agent))
            XCTAssertThrowsError(try ForemanSkills.render("{{Claude}}x{{all}}", for: agent))
            XCTAssertThrowsError(try ForemanSkills.render("{{}}x", for: agent))
            XCTAssertThrowsError(try ForemanSkills.render("a {{agy", for: agent)) {
                XCTAssertEqual($0 as? SkillRenderError, .unclosedMarker)
            }
            XCTAssertThrowsError(try ForemanSkills.render("a {{agy}}x", for: agent)) {
                XCTAssertEqual($0 as? SkillRenderError, .endsInsideAnAgentSegment)
            }
        }
    }

    // MARK: - The three variants of the shipped skills

    /// Every source renders for every agent, and no marker reaches a variant.
    func testEveryVariantRendersWithNoMarkerLeft() throws {
        for agent in SkillAgent.allCases {
            for (name, text) in try Self.variants(agent) {
                XCTAssertFalse(text.contains("{{"), "\(agent) \(name) holds a marker")
                XCTAssertFalse(text.contains("}}"), "\(agent) \(name) holds a marker")
                XCTAssertTrue(text.hasPrefix("---\nname: \(name)\n"), "\(agent) \(name)")
                XCTAssertTrue(text.hasSuffix("\n"))
                XCTAssertFalse(text.contains("\n\n\n"), "\(agent) \(name) holds a double blank line")
                XCTAssertFalse(text.contains(" \n"), "\(agent) \(name) holds a line that ends in a space")
            }
        }
    }

    /// Each skill of a variant types one start, and it is the agent's own
    /// command with the agent's own guard.
    func testEveryTypedStartIsTheAgentsOwn() throws {
        for agent in SkillAgent.allCases {
            let facts = try XCTUnwrap(Self.facts[agent])
            for (name, text) in try Self.variants(agent) {
                let starts = try Self.typedStarts(in: text)
                XCTAssertEqual(starts.count, 1, "\(agent) \(name): one typed start")
                for start in starts {
                    let command = start.hasSuffix("\\n") ? String(start.dropLast(2)) : start
                    XCTAssertTrue(command.hasPrefix(facts.startPrefix), "\(agent) \(name): \(start)")
                    XCTAssertTrue(command.hasSuffix(facts.startSuffix), "\(agent) \(name): \(start)")
                    let model = command.dropFirst(facts.startPrefix.count).dropLast(facts.startSuffix.count)
                    XCTAssertEqual(model, "<id>", "\(agent) \(name) starts with a fixed model")
                }
            }
        }
    }

    /// No start command, guard or dialog text of another agent.
    func testNoVariantHoldsAnotherAgentsStart() throws {
        for agent in SkillAgent.allCases {
            let facts = try XCTUnwrap(Self.facts[agent])
            for (name, text) in try Self.variants(agent) {
                for (other, otherFacts) in Self.facts where other != agent {
                    for phrase in otherFacts.own + [otherFacts.startPrefix] {
                        XCTAssertFalse(text.contains(phrase), "\(agent) \(name) holds `\(phrase)` of \(other)")
                    }
                }
                for phrase in facts.own where name == "foreman-loop" {
                    XCTAssertTrue(text.contains(phrase), "\(agent) \(name) lacks its own `\(phrase)`")
                }
            }
        }
    }

    /// Every typed `claude` start quotes the model id: zsh reads an
    /// ending such as `[1m]` as a glob and fails with `no matches found`.
    func testEveryClaudeStartQuotesTheModelId() throws {
        for (name, text) in try Self.variants(.claude) {
            let starts = try Self.typedStarts(in: text)
            XCTAssertFalse(starts.isEmpty, name)
            for start in starts {
                XCTAssertNotNil(start.range(of: #"claude --model '[^' ]+' "#, options: .regularExpression), "\(name): \(start)")
            }
            XCTAssertNil(text.range(of: #"claude --model [^' ]"#, options: .regularExpression), "\(name) types a bare id")
        }
    }

    /// The round prompt of every variant tells the crew to post `BLOCKER`
    /// and stop when a decision needs a human, and "One round", step 6,
    /// names `claude` in the variant of `claude` alone.
    func testEveryVariantHoldsTheBlockerRuleAndItsOwnAgentInStepSix() throws {
        for agent in SkillAgent.allCases {
            let text = try ForemanSkills.render(ForemanSkills.foremanLoop, for: agent)
                .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            XCTAssertTrue(
                text.contains("When a decision needs a human, the crew posts `BLOCKER`, then stops;"), "\(agent)"
            )
            XCTAssertEqual(text.contains("the bill exists only once `claude` exits"), agent == .claude, "\(agent)")
            XCTAssertEqual(text.contains("the bill exists only once the agent exits"), agent != .claude, "\(agent)")
            XCTAssertTrue(text.contains("round needs no more correction"), "\(agent)")
        }
    }

    /// "Monitor" names the background tool of the foreman's own agent.
    /// `Bash(run_in_background)` is the tool of Claude Code alone: Gemini
    /// CLI runs a shell command with `run_shell_command` and `is_background`.
    func testMonitorNamesTheAgentsOwnBackgroundTool() throws {
        let expected: [SkillAgent: String] = [
            .agy: "Run it with `run_command` and `WaitMsBeforeAsync`, so the command holds the wait",
            .gemini: "Run it with `run_shell_command` and `is_background`, so the command holds the wait",
            .claude: "Run it with `Bash(run_in_background)`, so the command holds the wait",
        ]
        for agent in SkillAgent.allCases {
            let text = try ForemanSkills.render(ForemanSkills.foremanLoop, for: agent)
                .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            XCTAssertTrue(text.contains(try XCTUnwrap(expected[agent])), "\(agent)")
        }
        for agent in [SkillAgent.agy, .gemini] {
            for (name, text) in try Self.variants(agent) {
                XCTAssertFalse(text.contains("run_in_background"), "\(agent) \(name) names a tool of another agent")
            }
        }
        for agent in [SkillAgent.agy, .claude] {
            for (name, text) in try Self.variants(agent) {
                XCTAssertFalse(text.contains("is_background"), "\(agent) \(name) names a tool of another agent")
            }
        }
        // The claude trust step has no "if needed": the mark always moves.
        for (name, text) in try Self.variants(.claude) {
            XCTAssertFalse(text.contains("if needed"), "claude \(name)")
        }
    }

    /// A crew runs on the foreman's own model (the human, 2026-12-31), so no
    /// skill names a model: no id, no family name, no `[1m]` ending.
    func testNoSkillTextNamesAModel() throws {
        let id = #"\b(claude|gemini|gpt)-[a-z0-9.\-]*[0-9]"#
        let family = #"(?i)\b(opus|sonnet|haiku|fable|neon|carbon|hydrogen|helium|flash)\b"#
        for agent in SkillAgent.allCases {
            for (name, text) in try Self.variants(agent) {
                for pattern in [id, family, #"\[1m\]"#] {
                    let found = text.range(of: pattern, options: .regularExpression).map { String(text[$0]) }
                    XCTAssertNil(found, "\(agent) \(name) names a model")
                }
            }
        }
        for old in ["`claude-opus-5-6`", "--model 'claude-fable-5-2'", "`gemini-4-neon-high`", "gemini-3.5-flash"] {
            XCTAssertNotNil(old.range(of: id, options: .regularExpression), "the pattern finds \(old)")
        }
    }

    /// The default rule, in each variant of each skill: the foreman's own
    /// `agentModel`, no `--model` when the row has none, and a reason for
    /// any other model.
    func testEverySkillStatesTheDefaultModelRule() throws {
        let loop = [
            "A crew runs on your own model: the `agentModel` of your own pane in `list_sessions` or `get_session`.",
            "When that field is absent, start the agent without `--model`.",
            "Choose another model only when the human, the project's `facts.md` or the task gives a reason",
            "Write the reason in one line of the round record or the chore line.",
            "A review crew and a triage session follow the same rule.",
            "the next round's fresh session runs on your model.",
        ]
        let short = [
            "`<id>` is the `agentModel` of your own pane in `get_session`; when that field is absent, leave out `--model`.",
            "Another model needs a reason from the human, the project's `facts.md` or the task",
        ]
        for agent in SkillAgent.allCases {
            for (name, text) in try Self.variants(agent) {
                let oneLine = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                for sentence in name == "foreman-loop" ? loop : short {
                    XCTAssertTrue(oneLine.contains(sentence), "\(agent) \(name) lacks: \(sentence)")
                }
            }
        }
    }

    /// The procedure is written once: outside the lines that hold an agent's
    /// own text, the three variants are the same.
    func testTheVariantsShareTheProcedure() throws {
        for (name, source) in ForemanSkills.files {
            let texts = try SkillAgent.allCases.map { try ForemanSkills.render(source, for: $0) }
            XCTAssertEqual(Set(texts).count, SkillAgent.allCases.count, "\(name): the variants differ")
            let lines = texts.map { Set($0.components(separatedBy: "\n")) }
            let common = lines.dropFirst().reduce(lines[0]) { $0.intersection($1) }
            for (agent, own) in zip(SkillAgent.allCases, lines) {
                let share = Double(common.count) / Double(own.count)
                XCTAssertGreaterThan(share, 0.8, "\(agent) \(name): \(own.subtracting(common).count) own lines")
            }
        }
    }

    /// The Scan rule of `corpus/00-request.md` is in the source, so every
    /// variant carries it.
    func testScanReadsAgainOnlyOnAChangedSum() throws {
        for agent in SkillAgent.allCases {
            let text = try ForemanSkills.render(ForemanSkills.foremanLoop, for: agent)
                .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            XCTAssertTrue(text.contains("Read both in full on the first scan and note their `shasum`."), "\(agent)")
            XCTAssertTrue(text.contains("read again only a file whose `shasum` changed"), "\(agent)")
            XCTAssertTrue(text.contains("Read `<knowledge>/LOOP.md` as \"Scan\", step 2, says"), "\(agent)")
        }
    }

    /// Claude Code 2.1.358 with Opus 5.6 offers no task tool, so the task
    /// list is conditional for every agent. The rule speaks of the list: a
    /// "skip every step that names a task" would drop `round open --task`.
    func testTheTaskListIsConditionalOnTaskTools() throws {
        for agent in SkillAgent.allCases {
            let text = try ForemanSkills.render(ForemanSkills.foremanLoop, for: agent)
                .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            let tools = "`TaskCreate`, `TaskUpdate`, `TaskList`"
                + (agent == .claude ? "; load deferred ones with `ToolSearch`" : "")
            XCTAssertTrue(
                text.contains(
                    "Keep a task list only when the session offers task tools (\(tools)); without them, skip every "
                        + "task-list instruction, and `STATE.md` and the chore files are the only record."
                ), "\(agent)"
            )
            XCTAssertFalse(text.contains("Keep a Claude Code task list"), "\(agent)")
        }
    }

    // MARK: - `kitterm skills install --agent`

    private func install(_ args: [String]) throws -> [String: String] {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kitterm-variants-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try SkillsCommand.run(["install"] + args + ["--dir", dir.path]) { _ in }
        var written: [String: String] = [:]
        for (name, _) in ForemanSkills.files {
            let file = dir.appendingPathComponent(name).appendingPathComponent("SKILL.md")
            written[name] = try String(contentsOf: file, encoding: .utf8)
        }
        return written
    }

    /// `--agent <agent> --dir <dir>` writes that agent's variant, in both
    /// spellings; `--dir` alone writes the `agy` variant.
    func testInstallWritesTheVariantOfTheAgent() throws {
        for agent in SkillAgent.allCases {
            let expected = Dictionary(uniqueKeysWithValues: try Self.variants(agent).map { ($0.name, $0.text) })
            XCTAssertEqual(try install(["--agent", agent.rawValue]), expected, "\(agent)")
            XCTAssertEqual(try install(["--agent=\(agent.rawValue)"]), expected, "\(agent)")
        }
        let agy = Dictionary(uniqueKeysWithValues: try Self.variants(.agy).map { ($0.name, $0.text) })
        XCTAssertEqual(try install([]), agy)
    }

    /// An unknown agent is refused with `--dir` too, and writes nothing.
    func testInstallRefusesAnUnknownAgent() {
        let dir = NSTemporaryDirectory() + "kitterm-variants-\(UUID().uuidString)"
        XCTAssertThrowsError(try SkillsCommand.run(["install", "--agent", "cluade", "--dir", dir]) { _ in })
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir))
    }
}
