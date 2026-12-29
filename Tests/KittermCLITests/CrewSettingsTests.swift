import Foundation
import XCTest

@testable import KittermCLI

/// The crew settings file (`one-rule-one-place`, completion condition 5):
/// `examples/foreman/crew-settings.json` equals its embedded copy byte for
/// byte, and holds the deny rules and the guard hook a crew session starts
/// with. A rule removed from the file fails here, not in a crew's push.
final class CrewSettingsTests: XCTestCase {
    private static let file = CLIFixture.repositoryRoot
        .appendingPathComponent("examples/foreman/crew-settings.json")

    func testTheFileEqualsTheEmbeddedCopy() throws {
        XCTAssertEqual(try Data(contentsOf: Self.file), Data(ForemanSkills.crewSettings.utf8))
    }

    /// Every file under `examples/foreman/` that is not a skill is a support
    /// file that `skills install` writes.
    func testEverySupportFileIsEmbedded() throws {
        let examples = Self.file.deletingLastPathComponent()
        let onDisk = try FileManager.default.contentsOfDirectory(atPath: examples.path)
            .filter { !$0.hasSuffix(".md") }
        XCTAssertEqual(Set(onDisk), Set(ForemanSkills.supportFiles.map { ($0.path as NSString).lastPathComponent }))
        for (path, contents) in ForemanSkills.supportFiles {
            let name = (path as NSString).lastPathComponent
            XCTAssertEqual(try Data(contentsOf: examples.appendingPathComponent(name)), Data(contents.utf8), path)
        }
    }

    /// The rules, in the syntax of Claude Code 2.1.322. A path in a
    /// `--settings` file anchors at the file's own folder, so the `Edit`
    /// rules start `//`, the filesystem root.
    func testTheDenyRules() throws {
        let settings = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(ForemanSkills.crewSettings.utf8)) as? [String: Any]
        )
        let deny = try XCTUnwrap((settings["permissions"] as? [String: Any])?["deny"] as? [String])
        XCTAssertEqual(deny, [
            "Bash(gh pr merge)",
            "Bash(gh pr merge *)",
            "Bash(kitterm start)",
            "Bash(kitterm start *)",
            "Bash(kitterm stop)",
            "Bash(kitterm stop *)",
            "Bash(kitterm restart)",
            "Bash(kitterm restart *)",
            "Edit(//**/.github/workflows/**)",
            "Edit(//**/docs/goals/*/goal.md)",
            "Edit(//**/docs/goals/*/corpus/**)",
        ])
        XCTAssertEqual(settings.keys.sorted(), ["hooks", "permissions"])
    }

    /// One `PreToolUse` hook on `Bash`. `|| exit 2` blocks the call when the
    /// guard cannot run (no `kitterm` on the PATH, or a build without
    /// `round guard`); Claude Code lets the call run on any other failing
    /// exit code.
    func testTheGuardHook() throws {
        let settings = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(ForemanSkills.crewSettings.utf8)) as? [String: Any]
        )
        let hooks = try XCTUnwrap(settings["hooks"] as? [String: [[String: Any]]])
        XCTAssertEqual(hooks.keys.sorted(), ["PreToolUse"])
        let entry = try XCTUnwrap(hooks["PreToolUse"]?.first)
        XCTAssertEqual(hooks["PreToolUse"]?.count, 1)
        XCTAssertEqual(entry["matcher"] as? String, "Bash")
        let commands = try XCTUnwrap(entry["hooks"] as? [[String: String]])
        XCTAssertEqual(commands, [["type": "command", "command": "kitterm round guard || exit 2"]])
    }

    /// The guard each agent's start carries: `agy` runs with
    /// `KITTERM_ROUND_GUARD=1` and `--mode auto`, `gemini` with
    /// `KITTERM_ROUND_GUARD=1` and the crew policy, `claude` with the crew
    /// settings file.
    private static let guards: [SkillAgent: (prefix: String, flag: String)] = [
        .agy: ("KITTERM_ROUND_GUARD=1 agy", "--mode auto"),
        .gemini: ("KITTERM_ROUND_GUARD=1 gemini", "--skip-trust --policy ~/.gemini/skills/foreman-loop/crew-policy.toml"),
        .claude: ("claude", "--settings ~/.claude/skills/foreman-loop/crew-settings.json"),
    ]

    /// Every session the three skills start runs the variant's own agent with
    /// that agent's guard, and each start in prose points at step 2 of
    /// "One round", which does.
    // Chartered (foreman-consistency r1, goal.md "Charter": "each variant
    // starts its own agent with that agent's guard"). Old: the three sources
    // each held one typed `KITTERM_ROUND_GUARD=1 agy ... --mode auto`, and
    // every "start `agy`" in prose pointed at step 2. New: the same holds in
    // each of the three variants, for its own agent and guard.
    func testEveryStartCommandInTheSkillsNamesTheSettings() throws {
        for agent in SkillAgent.allCases {
            let (guardPrefix, flag) = try XCTUnwrap(Self.guards[agent])
            var typed = 0
            for (name, source) in ForemanSkills.files {
                let text = try ForemanSkills.render(source, for: agent)
                let starts = try NSRegularExpression(pattern: #"(?:input|text)="[^"]*\b(?:agy|gemini|claude) --[^"]*""#)
                    .matches(in: text, range: NSRange(text.startIndex..., in: text))
                    .map { String(text[Range($0.range, in: text)!]) }
                typed += starts.count
                for start in starts {
                    XCTAssertTrue(
                        start.contains("=\"\(guardPrefix) --model ") && start.contains(flag),
                        "\(agent) \(name) starts a crew without its guard: \(start)"
                    )
                }
                let prose = text.components(separatedBy: "start `\(agent.rawValue)`").dropFirst()
                for after in prose {
                    XCTAssertTrue(after.hasPrefix(" as step 2"), "\(agent) \(name) starts in prose with no pointer to step 2")
                }
                if name == "foreman-loop" {
                    XCTAssertEqual(prose.count, 1, "\(agent) \(name): the restart points at step 2")
                }
            }
            XCTAssertEqual(typed, 3, "\(agent): one typed start in each skill")
        }
    }

    /// The skill starts each crew with the agent's guard and checks `round guard`.
    // Chartered (foreman-consistency r1, goal.md "Charter"). Old: the one
    // text held `KITTERM_ROUND_GUARD=1 agy --model <id> --mode auto`. New:
    // each variant holds its own start line. Correction 1 of round 3: the
    // `claude` line quotes the id, `--model '<id>'`, because zsh reads the
    // `[1m]` of `claude-opus-5-5[1m]` as a glob; the other two are unchanged.
    func testTheSkillStartsTheCrewWithTheFile() throws {
        for agent in SkillAgent.allCases {
            let (guardPrefix, flag) = try XCTUnwrap(Self.guards[agent])
            let text = try ForemanSkills.render(ForemanSkills.foremanLoop, for: agent)
            let id = agent == .claude ? "'<id>'" : "<id>"
            XCTAssertTrue(text.contains("text=\"\(guardPrefix) --model \(id) \(flag)\""), "\(agent)")
            XCTAssertTrue(text.contains("kitterm round guard --check"), "\(agent)")
        }
    }
}
