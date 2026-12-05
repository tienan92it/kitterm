import Foundation
import XCTest

@testable import KittermDaemon

/// Tests covering Gemini CLI transcript parsing, model formatting & pricing,
/// dual-agent usage rollups, and Gemini CLI hook configuration.
final class GeminiIntegrationTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kitterm-gemini-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func writeTranscript(_ name: String, lines: [String]) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let text = lines.joined(separator: "\n") + "\n"
        try Data(text.utf8).write(to: url)
        return url
    }

    // MARK: - ModelName & ModelPricing

    func testModelNameFormatsGeminiIds() {
        XCTAssertEqual(ModelName.name(for: "gemini-4-neon"), "Gemini 4 Neon")
        XCTAssertEqual(ModelName.name(for: "gemini-4-carbon"), "Gemini 4 Carbon")
        XCTAssertEqual(ModelName.name(for: "gemini-3.1-pro-preview"), "Gemini 3.1 Pro")
        XCTAssertEqual(ModelName.name(for: "gemini-3.1-pro-preview-customtools"), "Gemini 3.1 Pro")
        XCTAssertEqual(ModelName.name(for: "gemini-3.5-flash"), "Gemini 3.5 Flash")
        XCTAssertEqual(ModelName.name(for: "gemini-3.5-flash-lite"), "Gemini 3.5 Flash Lite")
        XCTAssertEqual(ModelName.name(for: "gemini-2.5-pro"), "Gemini 2.5 Pro")
        XCTAssertEqual(ModelName.name(for: "models/gemini-4-neon"), "models/gemini-4-neon")
        // Existing Claude rules unchanged.
        XCTAssertEqual(ModelName.name(for: "claude-fable-5-2"), "Fable 5.2")
    }

    func testModelPricingHasGeminiRates() {
        let neon = ModelPricing.rates(for: "gemini-4-neon")
        XCTAssertEqual(neon, ModelPricing(input: 3, cacheWrite5m: 0, cacheWrite1h: 0, cacheRead: 0.3, output: 15))
        XCTAssertEqual(ModelPricing.rates(for: "gemini-4-neon-high"), neon)
        XCTAssertEqual(ModelPricing.rates(for: "gemini-3.1-pro-preview-customtools"), ModelPricing.rates(for: "gemini-3.1-pro-preview"))
        XCTAssertNotNil(ModelPricing.rates(for: "gemini-3.5-flash"))
        XCTAssertNotNil(ModelPricing.rates(for: "gemini-3.5-flash-lite"))
        XCTAssertNil(ModelPricing.rates(for: "gemini-99-unknown"))
    }

    // MARK: - GeminiTranscript (bill, estimate, model, last message, firstTimestamp)

    func testGeminiJSONLTranscriptDeduplicatesAndBills() throws {
        // Simulates Gemini CLI 0.71.1 ChatRecordingService: message `m2` is written
        // first without tokens and then re-appended with tokens when usageMetadata lands.
        let file = try writeTranscript("session-2026-12-05-abc.jsonl", lines: [
            #"{"sessionId":"gem-sess-1","projectHash":"hash123","startTime":"2026-12-05T10:00:00.000Z","lastUpdated":"2026-12-05T10:05:00.000Z","kind":"main","directories":["/tmp/demo-repo"]}"#,
            #"{"id":"m1","timestamp":"2026-12-05T10:00:05.000Z","type":"user","content":[{"text":"Fix the bug"}]}"#,
            #"{"id":"m2","timestamp":"2026-12-05T10:01:00.000Z","type":"gemini","content":"Working on it.","model":"gemini-4-neon"}"#,
            #"{"id":"m2","timestamp":"2026-12-05T10:01:01.000Z","type":"gemini","content":"Working on it.","model":"gemini-4-neon","tokens":{"input":100000,"output":5000,"cached":80000,"thoughts":2000,"tool":0,"total":107000}}"#,
            #"{"id":"m3","timestamp":"2026-12-05T10:04:50.000Z","type":"gemini","content":[{"text":"Done and tested."}],"model":"gemini-4-neon","tokens":{"input":200000,"output":10000,"cached":150000,"thoughts":3000,"tool":0,"total":213000}}"#,
            #"{"$set":{"lastUpdated":"2026-12-05T10:05:00.000Z"}}"#,
        ])

        XCTAssertTrue(GeminiTranscript.isGeminiTranscript(path: file.path))

        // Bill: uncached input = (100k-80k) + (200k-150k) = 70,000; cached = 230,000;
        // billable output = (5k+2k) + (10k+3k) = 20,000; thinking = 5,000.
        // Cost at Gemini 4 Neon ($3/1M in, $0.3/1M cacheRead, $15/1M out):
        //   0.07 * 3 + 0.23 * 0.3 + 0.02 * 15 = 0.21 + 0.069 + 0.30 = $0.579.
        guard case .bill(let bill) = TranscriptBill.read(path: file.path) else {
            return XCTFail("expected a bill from Gemini transcript")
        }
        XCTAssertEqual(bill.sessionId, "gem-sess-1")
        XCTAssertEqual(bill.totalDuration, 300_000)
        XCTAssertEqual(bill.totalCostUSD, 0.579, accuracy: 0.0001)
        let neonUsage = try XCTUnwrap(bill.modelUsage["gemini-4-neon"])
        XCTAssertEqual(neonUsage.inputTokens, 70_000)
        XCTAssertEqual(neonUsage.cacheReadInputTokens, 230_000)
        XCTAssertEqual(neonUsage.outputTokens, 20_000)
        XCTAssertEqual(neonUsage.thinkingTokens, 5_000)

        // Model & Last Message & First Timestamp
        XCTAssertEqual(TranscriptModel.read(path: file.path), .model("gemini-4-neon"))
        guard case .message(let last) = TranscriptLastMessage.read(path: file.path) else {
            return XCTFail("expected last message")
        }
        XCTAssertEqual(last.text, "Done and tested.")
        XCTAssertEqual(TranscriptEstimateCache.firstTimestamp(ofTranscriptAt: file.path), TranscriptUsage.parseUTC("2026-12-05T10:00:00.000Z"))

        // Live estimate matches bill arithmetic
        let cache = TranscriptEstimateCache()
        guard case .estimate(let est) = cache.estimate(forTranscriptAt: file.path) else {
            return XCTFail("expected estimate")
        }
        XCTAssertEqual(est.turns, 2)
        XCTAssertEqual(est.costUSD, 0.579, accuracy: 0.0001)
        XCTAssertEqual(est.inTokens, 300_000)
        XCTAssertEqual(est.cacheReadTokens, 230_000)
        XCTAssertEqual(est.outTokens, 20_000)
    }

    // MARK: - UsageRollup scans Gemini CLI chats + projects.json

    func testUsageRollupCombinesGeminiTranscriptsWithProjectsMap() throws {
        let claudeRoot = tempDir.appendingPathComponent("claude-projects", isDirectory: true)
        let geminiHome = tempDir.appendingPathComponent("gemini-home", isDirectory: true)
        let repoRoot = tempDir.appendingPathComponent("my-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoRoot, withIntermediateDirectories: true)

        // Write ~/.gemini/projects.json mapping repoRoot -> "my-repo"
        try FileManager.default.createDirectory(at: geminiHome, withIntermediateDirectories: true)
        let projectsJSON = try JSONSerialization.data(withJSONObject: ["projects": [repoRoot.path: "my-repo"]])
        try projectsJSON.write(to: geminiHome.appendingPathComponent("projects.json"))

        // Write ~/.gemini/tmp/my-repo/chats/session-2026-12-05.jsonl (without `directories` so projects.json is exercised)
        let chatFile = geminiHome.appendingPathComponent("tmp/my-repo/chats/session-2026-12-05.jsonl")
        try FileManager.default.createDirectory(at: chatFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let content = [
            #"{"sessionId":"g1","projectHash":"h1","startTime":"2026-12-05T12:00:00.000Z","lastUpdated":"2026-12-05T12:02:00.000Z","kind":"main"}"#,
            #"{"id":"g-m1","timestamp":"2026-12-05T12:01:00.000Z","type":"gemini","content":"ok","model":"gemini-4-neon","tokens":{"input":1000000,"output":100000,"cached":0,"thoughts":0,"tool":0,"total":1100000}}"#,
        ].joined(separator: "\n") + "\n"
        try Data(content.utf8).write(to: chatFile)

        let projectsFile = tempDir.appendingPathComponent("kitterm-projects.json")
        let canonicalRepo = ProjectStore.canonicalRoot(repoRoot.path)
        let registeredJSON = try JSONSerialization.data(withJSONObject: [
            "version": 1,
            "projects": [["id": "my-repo", "name": "my-repo", "root": canonicalRepo]],
        ])
        try registeredJSON.write(to: projectsFile)
        let store = ProjectStore(url: projectsFile)

        let rollupFile = tempDir.appendingPathComponent("usage-daily.json")
        let utc = TimeZone(identifier: "UTC")!
        let rollup = UsageRollup(
            file: rollupFile,
            transcriptsRoot: claudeRoot,
            geminiHome: geminiHome,
            projects: store,
            zone: utc
        )
        let refresh = rollup.refresh()
        XCTAssertEqual(refresh.scanned, 1)
        XCTAssertEqual(refresh.read, 1)

        let day = DayKey("2026-12-05")!
        let report = rollup.daily(from: day, to: day)
        // 1M input ($3) + 0.1M output ($1.5) = $4.50
        XCTAssertEqual(report.totals.costUSD, 4.5, accuracy: 0.001)
        XCTAssertEqual(report.totals.sessions, 1)
        XCTAssertEqual(report.models.first?.model, "gemini-4-neon")
        XCTAssertEqual(report.models.first?.name, "Gemini 4 Neon")
        XCTAssertEqual(report.projects.first?.name, "my-repo")
        XCTAssertEqual(UsageRollup.SessionRole.of(cwd: "/repo/.gemini/worktrees/slug"), .crew)
    }

    // MARK: - AgentHooks Gemini JSON

    func testGeminiHookSettingsJSONHasAllLifecycleEvents() throws {
        let json = AgentHooks.geminiSettingsJSON()
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual((obj["hooksConfig"] as? [String: Any])?["enabled"] as? Bool, true)
        let hooks = try XCTUnwrap(obj["hooks"] as? [String: Any])
        XCTAssertEqual(Set(hooks.keys), ["SessionStart", "BeforeAgent", "BeforeTool", "Notification", "AfterAgent"])
    }
}
