import Foundation
import XCTest

@testable import KittermCLI

/// `SkillHistory` holds the hash of every text kitterm wrote for a skill
/// file (`foreman-consistency`, completion condition 3: "a copy of any
/// version that a release shipped reads `behind`").
final class SkillHistoryTests: XCTestCase {
    /// Every text this binary writes is in the history. A changed variant
    /// fails here until its new hash is added, so the hash of a text is
    /// listed before a release can ship the text.
    func testTheHistoryHoldsEveryCurrentText() throws {
        for agent in SkillAgent.allCases {
            for (path, contents) in try ForemanSkills.installed(for: agent) {
                let hash = SkillHistory.hash(Data(contents.utf8))
                XCTAssertTrue(
                    SkillHistory.hashes[path]?.contains(hash) == true,
                    "\(agent) \(path): add \(hash) to SkillHistory.sinceVariants, and remove no old hash"
                )
            }
        }
    }

    /// The texts of v0.19.0 to v0.56.0, read from the tags on 2026-12-29: 24
    /// of `foreman-loop.md`, 13 of `review-crew.md`, 12 of `triage.md`.
    func testTheHistoryHoldsTheReleasesBeforeVariants() {
        XCTAssertEqual(SkillHistory.beforeVariants["foreman-loop/SKILL.md"]?.count, 24)
        XCTAssertEqual(SkillHistory.beforeVariants["review-crew/SKILL.md"]?.count, 13)
        XCTAssertEqual(SkillHistory.beforeVariants["triage/SKILL.md"]?.count, 12)
        XCTAssertEqual(SkillHistory.beforeVariants.count, 3)
        let all = SkillHistory.beforeVariants.keys.sorted().flatMap { SkillHistory.beforeVariants[$0] ?? [] }
        XCTAssertEqual(Set(all).count, 49, "no duplicate")
        XCTAssertEqual(
            SkillHistory.hash(Data(all.joined(separator: "\n").utf8)),
            "31803b94a3d38d06c7bdb9732cd9d95054637718cd215701319440339487ca4b",
            "a hash of a shipped release changed or left the history"
        )
        for (path, hashes) in SkillHistory.beforeVariants {
            XCTAssertTrue(Set(hashes).isSubset(of: SkillHistory.hashes[path] ?? []), path)
        }
        for hash in SkillHistory.hashes.values.joined() {
            XCTAssertEqual(hash.count, 64, hash)
            XCTAssertTrue(hash.allSatisfy { $0.isHexDigit && !$0.isUppercase }, hash)
        }
        XCTAssertEqual(
            Set(SkillHistory.hashes.keys), Set(try ForemanSkills.installed(for: .agy).map(\.path)),
            "one list per installed file"
        )
    }

    /// The state of a file from its bytes.
    func testState() {
        let known: Set<String> = [SkillHistory.hash(Data("old\n".utf8)), SkillHistory.hash(Data("new\n".utf8))]
        XCTAssertEqual(SkillHistory.state(of: nil, expected: "new\n", known: known), .missing)
        XCTAssertEqual(SkillHistory.state(of: Data("new\n".utf8), expected: "new\n", known: known), .current)
        XCTAssertEqual(SkillHistory.state(of: Data("old\n".utf8), expected: "new\n", known: known), .behind)
        XCTAssertEqual(SkillHistory.state(of: Data("old\n\n".utf8), expected: "new\n", known: known), .edited)
        XCTAssertEqual(SkillHistory.state(of: Data([0xff, 0xfe]), expected: "new\n", known: known), .edited)
    }

    // MARK: - Against the release tags

    private func git(_ args: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", CLIFixture.repositoryRoot.path] + args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        waitForExit(of: process, output: "git \(args.joined(separator: " "))")
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "git", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "git \(args.joined(separator: " ")) exited \(process.terminationStatus)"
            ])
        }
        return data
    }

    /// What was released is what the release tags hold. For every `v*` tag,
    /// each file under `examples/foreman/` must read `behind` or `current`
    /// as an installed file: the raw source for a tag before the variants,
    /// each rendered variant after. This fails when a text changed after a
    /// release and its old hash is not in the history.
    func testEveryTextOfAReleaseTagIsInTheHistory() throws {
        let tags = String(decoding: try git(["tag", "--list", "v*"]), as: UTF8.self)
            .split(separator: "\n").map(String.init)
        guard !tags.isEmpty else {
            throw XCTSkip(
                "this checkout has no release tag (`git tag --list 'v*'` is empty, as in a shallow clone), "
                    + "so the texts that a release shipped cannot be read; run `git fetch --tags`"
            )
        }
        let installedPath = Dictionary(
            uniqueKeysWithValues: ForemanSkills.files.map { ("\($0.name).md", "\($0.name)/SKILL.md") }
                + ForemanSkills.supportFiles.map { path, _ in (String(path.split(separator: "/").last!), path) }
        )
        // One blob per distinct text; most tags repeat the blobs of the tag before.
        var checked: Set<String> = []
        var texts = 0
        for tag in tags {
            let tree = String(decoding: try git(["ls-tree", tag, "examples/foreman/"]), as: UTF8.self)
            for entry in tree.split(separator: "\n") {
                // `<mode> blob <sha>\t<path>`
                let fields = entry.split(separator: "\t")
                let blob = String(fields[0].split(separator: " ")[2])
                let name = String(fields[1].dropFirst("examples/foreman/".count))
                guard let path = installedPath[name], checked.insert("\(name) \(blob)").inserted else { continue }
                let source = String(decoding: try git(["cat-file", "blob", blob]), as: UTF8.self)
                let shipped = name.hasSuffix(".md") && source.contains("{{")
                    ? try SkillAgent.allCases.map { try ForemanSkills.render(source, for: $0) }
                    : [source]
                for text in shipped {
                    texts += 1
                    let hash = SkillHistory.hash(Data(text.utf8))
                    XCTAssertTrue(
                        SkillHistory.hashes[path]?.contains(hash) == true,
                        "\(tag) shipped \(path) as \(hash), which SkillHistory does not hold"
                    )
                }
            }
        }
        XCTAssertGreaterThanOrEqual(texts, 49 + 2, "the tags hold the 49 texts before variants and the support files")
    }
}
