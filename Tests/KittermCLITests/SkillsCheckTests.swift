import Foundation
import XCTest

@testable import KittermCLI

/// `kitterm skills check` and `kitterm skills update` (`foreman-consistency`,
/// completion conditions 3 and 4). Every directory is a scratch directory:
/// a run with no flag gets its three "default" directories from the test.
final class SkillsCheckTests: XCTestCase {
    private var home: URL!
    /// Files a test made unreadable; `tearDown` gives the mode back.
    private var unreadable: [URL] = []

    override func setUpWithError() throws {
        home = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kitterm-skills-check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for file in unreadable {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        }
        try? FileManager.default.removeItem(at: home)
    }

    private func directory(_ agent: SkillAgent) -> URL {
        home.appendingPathComponent(agent.rawValue, isDirectory: true)
    }

    private var defaults: [(agent: SkillAgent, directory: String)] {
        SkillAgent.allCases.map { ($0, directory($0).path) }
    }

    @discardableResult
    private func run(_ args: [String], known: [String: Set<String>] = SkillHistory.hashes) throws -> [String] {
        var lines: [String] = []
        try SkillsCommand.run(args, defaults: defaults, known: known) { lines.append($0) }
        return lines
    }

    private func file(_ agent: SkillAgent, _ path: String) -> URL {
        directory(agent).appendingPathComponent(path)
    }

    /// Every file under the scratch home with its bytes and its mtime: equal
    /// snapshots mean that a command wrote nothing.
    private func snapshot() throws -> [String: String] {
        var result: [String: String] = [:]
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(atPath: home.path))
        for case let relative as String in enumerator {
            let path = home.appendingPathComponent(relative).path
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            let bytes = FileManager.default.contents(atPath: path).map { SkillHistory.hash($0) } ?? "-"
            result[relative] = "\(attributes[.type] ?? "") \(attributes[.modificationDate] ?? "") \(bytes)"
        }
        return result
    }

    private func paths(_ agent: SkillAgent) throws -> [String] {
        try ForemanSkills.installed(for: agent).map { file(agent, $0.path).path }
    }

    // MARK: - check

    /// A fresh install reads `current`, one line per file, and `check` writes nothing.
    func testCheckReadsAFreshInstallAsCurrent() throws {
        for agent in SkillAgent.allCases {
            try run(["install", "--agent", agent.rawValue])
            let before = try snapshot()
            XCTAssertEqual(
                try run(["check", "--agent", agent.rawValue]), try paths(agent).map { "current \($0)" }, "\(agent)")
            XCTAssertEqual(try snapshot(), before, "\(agent): check wrote")
        }
    }

    /// With no flag, `check` covers each default directory that holds a
    /// kitterm skill, with that directory's variant, and creates none.
    func testCheckWithNoFlagCoversTheDirectoriesThatHoldASkill() throws {
        XCTAssertEqual(try run(["check"]), ["no kitterm skill installed"])
        XCTAssertEqual(try snapshot(), [:])

        try run(["install", "--agent", "claude"])
        try run(["install", "--agent", "gemini"])
        // A directory with other skills, and no kitterm skill, is not covered.
        try FileManager.default.createDirectory(
            at: file(.agy, "my-own-skill"), withIntermediateDirectories: true)
        try Data("mine\n".utf8).write(to: file(.agy, "my-own-skill/SKILL.md"))
        let before = try snapshot()

        let expected = try (paths(.gemini) + paths(.claude)).map { "current \($0)" }
        XCTAssertEqual(try run(["check"]), expected)
        XCTAssertEqual(try snapshot(), before)
    }

    /// The four states. A text of an older release reads `behind` for a skill
    /// and for a support file; the `agy` variant in the directory of `claude`
    /// reads `behind` too, with the shipped history.
    func testCheckNamesTheFourStates() throws {
        try run(["install", "--agent", "claude"])
        let old = "an older shipped text\n"
        try Data(old.utf8).write(to: file(.claude, "foreman-loop/SKILL.md"))
        try Data(old.utf8).write(to: file(.claude, "foreman-loop/crew-settings.json"))
        try Data("# mine\n".utf8).write(to: file(.claude, "review-crew/SKILL.md"))
        try FileManager.default.removeItem(at: file(.claude, "triage"))
        var known = SkillHistory.hashes
        known["foreman-loop/SKILL.md", default: []].insert(SkillHistory.hash(Data(old.utf8)))
        known["foreman-loop/crew-settings.json", default: []].insert(SkillHistory.hash(Data(old.utf8)))
        let before = try snapshot()

        let all = try paths(.claude)
        XCTAssertEqual(
            try run(["check", "--agent", "claude"], known: known),
            [
                "behind \(all[0])",
                "edited \(all[1]) (kitterm skills install --agent claude overwrites the edits)",
                "missing \(all[2])",
                "behind \(all[3])",
                "current \(all[4])",
            ]
        )
        // The same bytes with the shipped history: no release wrote them.
        XCTAssertEqual(try run(["check", "--agent", "claude"])[0], "edited \(all[0]) (kitterm skills install --agent claude overwrites the edits)")
        XCTAssertEqual(try snapshot(), before, "check wrote")

        // v0.54.0 to v0.56.0 wrote an `agy` text into the directory of `claude`.
        let mixed = home.appendingPathComponent("mixed", isDirectory: true)
        try run(["install", "--agent", "agy", "--dir", mixed.path])
        let lines = try run(["check", "--agent", "claude", "--dir", mixed.path])
        XCTAssertEqual(lines.prefix(3).map { $0.prefix(7) }, ["behind ", "behind ", "behind "], "\(lines)")
        XCTAssertEqual(lines.suffix(2).map { $0.prefix(8) }, ["current ", "current "], "the support files are shared")
    }

    /// With `--dir`, the line of an `edited` file names the directory in the command.
    func testTheEditedLineNamesTheDirectory() throws {
        let other = home.appendingPathComponent("other", isDirectory: true)
        try run(["install", "--dir", other.path])
        try Data("# mine\n".utf8).write(to: other.appendingPathComponent("triage/SKILL.md"))
        XCTAssertEqual(
            try run(["check", "--agent", "agy", "--dir", other.path])[2],
            "edited \(other.path)/triage/SKILL.md (kitterm skills install --agent agy --dir \(other.path) overwrites the edits)"
        )
    }

    /// `--dir` with no `--agent`: the default directory of an agent takes
    /// that agent, so `update` never rewrites the skills of `claude` as
    /// `agy`. Any other directory is refused before a file is read.
    func testDirWithNoAgentTakesTheAgentOfADefaultDirectoryAndRefusesAnyOther() throws {
        try run(["install", "--agent", "claude"])
        let all = try paths(.claude)
        let before = try snapshot()
        for directory in [directory(.claude).path, directory(.claude).path + "/", directory(.claude).path + "/triage/.."] {
            XCTAssertEqual(try run(["check", "--dir", directory]).map { $0.prefix(8) }, Array(repeating: "current ", count: 5))
            XCTAssertEqual(try run(["update", "--dir", directory]), all.map { "unchanged \($0)" })
        }
        XCTAssertEqual(try snapshot(), before, "update rewrote the skills of claude")

        let other = home.appendingPathComponent("other", isDirectory: true)
        try run(["install", "--agent", "claude", "--dir", other.path])
        let untouched = try snapshot()
        for command in ["check", "update"] {
            XCTAssertThrowsError(try run([command, "--dir", other.path])) { error in
                guard case CLIError.unknownOption(let text) = error else { return XCTFail("\(error)") }
                XCTAssertTrue(text.contains("--dir \(other.path) is not the default skills directory of an agent"), text)
                XCTAssertTrue(text.contains("add --agent agy|gemini|claude"), text)
            }
        }
        XCTAssertEqual(try snapshot(), untouched)
        // `install` keeps its default: `--dir` alone writes the `agy` variant.
        let fresh = home.appendingPathComponent("fresh", isDirectory: true)
        try run(["install", "--dir", fresh.path])
        XCTAssertEqual(try run(["check", "--agent", "agy", "--dir", fresh.path]).map { $0.prefix(8) },
                       Array(repeating: "current ", count: 5))
    }

    /// One write that fails does not stop `update`: the file is named with
    /// the reason, the later files and directories are still updated, and
    /// the command fails at the end.
    func testAFailedWriteIsNamedAndTheRunGoesOn() throws {
        try run(["install", "--agent", "agy"])
        try run(["install", "--agent", "claude"])
        // The `gemini` variant stands in for the text of an older release.
        let old = try ForemanSkills.render(ForemanSkills.foremanLoop, for: .gemini)
        let oldTriage = try ForemanSkills.render(ForemanSkills.triage, for: .gemini)
        try Data(old.utf8).write(to: file(.agy, "foreman-loop/SKILL.md"))
        try Data(oldTriage.utf8).write(to: file(.agy, "triage/SKILL.md"))
        try Data(old.utf8).write(to: file(.claude, "foreman-loop/SKILL.md"))
        // An atomic write needs to create a file beside the target.
        let locked = file(.agy, "foreman-loop")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }

        var lines: [String] = []
        XCTAssertThrowsError(try SkillsCommand.run(["update"], defaults: defaults) { lines.append($0) }) { error in
            XCTAssertEqual(
                error.localizedDescription,
                "skills update failed: 1 of the files could not be written; each `failed` line gives the path and the reason"
            )
        }
        let agy = try paths(.agy)
        let claude = try paths(.claude)
        XCTAssertEqual(lines.count, 10, "\(lines)")
        XCTAssertTrue(lines[0].hasPrefix("failed \(agy[0]): "), lines[0])
        XCTAssertGreaterThan(lines[0].count, "failed \(agy[0]): ".count, "the reason is there")
        XCTAssertEqual(lines[2], "updated \(agy[2])")
        XCTAssertEqual(lines[5], "updated \(claude[0])")
        XCTAssertEqual(try Data(contentsOf: file(.agy, "foreman-loop/SKILL.md")), Data(old.utf8))
        XCTAssertEqual(
            try String(contentsOf: file(.claude, "foreman-loop/SKILL.md"), encoding: .utf8),
            try ForemanSkills.render(ForemanSkills.foremanLoop, for: .claude)
        )
    }

    func testCheckAndUpdateRefuseABadOption() {
        for command in ["check", "update"] {
            XCTAssertThrowsError(try run([command, "--bogus"]))
            XCTAssertThrowsError(try run([command, "--agent", "cluade"]))
            XCTAssertThrowsError(try run([command, "--dir"]))
        }
        XCTAssertEqual(try? snapshot(), [:])
    }

    // MARK: - update

    /// `update` rewrites a `behind` file, leaves an `edited` file and names
    /// it, and installs nothing in a directory with no kitterm skill.
    func testUpdateRewritesBehindAndLeavesEdited() throws {
        try run(["install", "--agent", "claude"])
        // The `agy` variant stands in for the text of an older release.
        let old = try ForemanSkills.render(ForemanSkills.foremanLoop, for: .agy)
        try Data(old.utf8).write(to: file(.claude, "foreman-loop/SKILL.md"))
        try Data("# mine\n".utf8).write(to: file(.claude, "review-crew/SKILL.md"))

        let all = try paths(.claude)
        XCTAssertEqual(
            try run(["update"]),
            [
                "updated \(all[0])",
                "edited \(all[1]) (kitterm skills install --agent claude overwrites the edits)",
                "unchanged \(all[2])",
                "unchanged \(all[3])",
                "unchanged \(all[4])",
            ]
        )
        XCTAssertEqual(
            try String(contentsOf: file(.claude, "foreman-loop/SKILL.md"), encoding: .utf8),
            try ForemanSkills.render(ForemanSkills.foremanLoop, for: .claude)
        )
        XCTAssertEqual(try Data(contentsOf: file(.claude, "review-crew/SKILL.md")), Data("# mine\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory(.agy).path), "no skill, no install")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory(.gemini).path), "no skill, no install")

        // A second run changes nothing.
        let before = try snapshot()
        XCTAssertEqual(try run(["update"]).map { $0.prefix(7) }, ["unchang", "edited ", "unchang", "unchang", "unchang"])
        XCTAssertEqual(try snapshot(), before)
    }

    /// A missing skill stays missing. A missing support file is written
    /// beside a `SKILL.md` that is current after the run, and not beside an
    /// edited one.
    func testUpdateInstallsNoMissingSkill() throws {
        try run(["install", "--agent", "gemini"])
        try FileManager.default.removeItem(at: file(.gemini, "triage"))
        try FileManager.default.removeItem(at: file(.gemini, "foreman-loop/crew-policy.toml"))
        let all = try paths(.gemini)
        XCTAssertEqual(
            try run(["update", "--agent", "gemini"]),
            ["unchanged \(all[0])", "unchanged \(all[1])", "missing \(all[2])", "unchanged \(all[3])", "wrote \(all[4])"]
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(.gemini, "triage").path))

        try FileManager.default.removeItem(at: file(.gemini, "foreman-loop/crew-policy.toml"))
        try Data("# mine\n".utf8).write(to: file(.gemini, "foreman-loop/SKILL.md"))
        XCTAssertEqual(try run(["update", "--agent", "gemini"])[4], "missing \(all[4])")
        XCTAssertFalse(FileManager.default.fileExists(atPath: all[4]))
    }

    /// `update` never writes through or over a symlink: a linked `SKILL.md`,
    /// a linked support file and a linked skill directory read `edited`, and
    /// the link and its target keep their bytes.
    func testUpdateNeverWritesThroughASymlink() throws {
        try run(["install", "--agent", "claude"])
        let old = try ForemanSkills.render(ForemanSkills.triage, for: .agy)
        let outside = home.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(
            at: outside.appendingPathComponent("review-crew"), withIntermediateDirectories: true)
        // Each target holds a text that `update` would rewrite in a plain file.
        let targets = ["triage.md", "settings.json", "review-crew/SKILL.md"].map(outside.appendingPathComponent)
        for target in targets { try Data(old.utf8).write(to: target) }

        let links = [file(.claude, "triage/SKILL.md"), file(.claude, "foreman-loop/crew-settings.json"), file(.claude, "review-crew")]
        for (link, target) in zip(links, [targets[0], targets[1], outside.appendingPathComponent("review-crew")]) {
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        }
        let before = try snapshot()

        let all = try paths(.claude)
        let reason = "(a symlink: kitterm does not write through it)"
        let expected = [
            "unchanged \(all[0])", "edited \(all[1]) \(reason)", "edited \(all[2]) \(reason)",
            "edited \(all[3]) \(reason)", "unchanged \(all[4])",
        ]
        XCTAssertEqual(try run(["update", "--agent", "claude"]), expected)
        XCTAssertEqual(try run(["update"]), expected)
        XCTAssertEqual(try run(["check"]), expected.map { $0.replacingOccurrences(of: "unchanged ", with: "current ") })
        XCTAssertEqual(try snapshot(), before, "a link or its target changed")
        for target in targets { XCTAssertEqual(try Data(contentsOf: target), Data(old.utf8)) }
    }

    /// A file that exists and cannot be read is never `missing`: `check` and
    /// `update` print it as `edited` with the reason, and `update` writes
    /// neither it nor a support file beside it.
    func testAnUnreadableFileIsNamedAndNeverWritten() throws {
        try run(["install", "--agent", "claude"])
        let old = try ForemanSkills.render(ForemanSkills.triage, for: .agy)
        let skill = file(.claude, "foreman-loop/SKILL.md")
        let triage = file(.claude, "triage/SKILL.md")
        try Data(old.utf8).write(to: triage)
        try FileManager.default.removeItem(at: file(.claude, "foreman-loop/crew-policy.toml"))
        unreadable = [skill, triage]
        for file in unreadable {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        }
        XCTAssertNil(FileManager.default.contents(atPath: triage.path), "mode 000 must stop this user's read")

        let all = try paths(.claude)
        for command in ["check", "update"] {
            let lines = try run([command])
            let same = command == "check" ? "current" : "unchanged"
            XCTAssertEqual(lines.count, 5)
            for index in [0, 2] {
                XCTAssertTrue(
                    lines[index].hasPrefix("edited \(all[index]) (cannot be read, so kitterm does not write it: "),
                    lines[index])
            }
            XCTAssertEqual(lines[1], "\(same) \(all[1])")
            XCTAssertEqual(lines[3], "\(same) \(all[3])")
            XCTAssertEqual(lines[4], "missing \(all[4])", "no support file beside a skill that cannot be read")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: all[4]))
        for file in unreadable {
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        }
        XCTAssertEqual(try Data(contentsOf: triage), Data(old.utf8), "update wrote a file that it could not read")
        XCTAssertEqual(
            try String(contentsOf: skill, encoding: .utf8), try ForemanSkills.render(ForemanSkills.foremanLoop, for: .claude))
    }

    // MARK: - "Upkeep" (completion condition 5)

    /// "Upkeep" of every variant runs the check at start and before each
    /// round, and says what the human runs on `behind` and on `edited`.
    func testUpkeepRunsTheCheckAndNamesTheHumansCommand() throws {
        for agent in SkillAgent.allCases {
            let text = try ForemanSkills.render(ForemanSkills.foremanLoop, for: agent)
            let start = try XCTUnwrap(text.range(of: "\n## Upkeep\n"))
            let end = try XCTUnwrap(text.range(of: "\n## Scan\n"))
            let upkeep = text[start.upperBound..<end.lowerBound]
                .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            for sentence in [
                "Run `kitterm skills check` now and again before each round.",
                "On `behind`, tell the human to run `kitterm skills update`.",
                "On `edited`, name the file and tell the human that `kitterm skills install --agent <agent>` overwrites the edits.",
            ] {
                XCTAssertTrue(upkeep.contains(sentence), "\(agent): \(sentence)")
            }
            // The first load after an install can return the old text, so the claude
            // foreman reads the file on disk and follows it.
            XCTAssertEqual(
                upkeep.contains("invoke this skill again, read its `SKILL.md`, and follow that file."),
                agent == .claude, "\(agent)")
            XCTAssertFalse(upkeep.contains("Claude Code then reads the new text"), "\(agent)")
            XCTAssertEqual(upkeep.contains("the human starts you again"), agent != .claude, "\(agent)")
        }
    }

    /// The agy and gemini texts did not change: their hashes are the ones that
    /// `SkillHistory.sinceVariants` held before the claude sentence changed.
    func testTheAgyAndGeminiForemanLoopTextsAreUnchanged() throws {
        let known = [
            SkillAgent.agy: "21967ac8bca4b04e580440d2fd267c15b39847c8f15694f9f47ee43f83cf0fee",
            SkillAgent.gemini: "ea84909ea6988c941af9a1bcf24f3f60d51e39b07ceab51d1f5600c7b0c2c866",
        ]
        for (agent, hash) in known {
            let text = try ForemanSkills.render(ForemanSkills.foremanLoop, for: agent)
            XCTAssertEqual(SkillHistory.hash(Data(text.utf8)), hash, "\(agent)")
        }
    }
}
