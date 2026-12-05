import Foundation
import XCTest

@testable import KittermDaemon

/// End-to-end daemon tests for Antigravity CLI (`agy`) integration:
/// - `AgyTranscript` sniffing, parsing, token/cost math, model & last message
/// - `TranscriptBill`, `TranscriptEstimateCache`, `TranscriptModel`, `TranscriptLastMessage` dispatch
/// - `ModelName` and `ModelPricing` for Antigravity effort-suffixed model IDs
/// - `UsageRollup` scanning `<agyHome>/brain/<id>/.system_generated/logs/transcript.jsonl`
/// - `AgentJoin.parse` for camelCase `conversationId` + `transcriptPath` (with `~/` expansion)
/// - `AgentHooks.agyHooksJSON()`
final class AgyIntegrationTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kitterm-agy-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func writeAgyTranscript(conversationId: String = "ec33ebf9-0cba-4100-8142-c61503f6c587") throws -> URL {
        let logsDir = tempDir
            .appendingPathComponent("brain", isDirectory: true)
            .appendingPathComponent(conversationId, isDirectory: true)
            .appendingPathComponent(".system_generated", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let file = logsDir.appendingPathComponent("transcript.jsonl")
        let lines = [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-05T10:00:00Z","content":"fix the bug"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-05T10:00:05Z","model":"gemini-4-neon-high","input_tokens":100000,"cache_read_tokens":200000,"output_tokens":10000,"thinking":"checking files"}"#,
            #"{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-05T10:01:00Z","model":"gemini-4-neon-high","input_tokens":50000,"cache_read_tokens":300000,"output_tokens":5000,"content":"Fixed and verified with tests."}"#,
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
        return file
    }

    func testModelNameAndPricingForAgyModels() {
        XCTAssertEqual(ModelName.name(for: "gemini-4-neon-high"), "Gemini 4 Neon · High")
        XCTAssertEqual(ModelName.name(for: "gemini-4-neon-xhigh"), "Gemini 4 Neon · XHigh")
        XCTAssertEqual(ModelName.name(for: "gemini-4-hydrogen-medium"), "Gemini 4 Hydrogen · Medium")
        XCTAssertEqual(ModelName.name(for: "gemini-4-hydrogen-low"), "Gemini 4 Hydrogen · Low")
        XCTAssertEqual(ModelName.name(for: "gemini-4-neon"), "Gemini 4 Neon")

        let neon = ModelPricing.rates(for: "gemini-4-neon")
        XCTAssertNotNil(neon)
        XCTAssertEqual(ModelPricing.rates(for: "gemini-4-neon-high"), neon)
        XCTAssertEqual(ModelPricing.rates(for: "gemini-4-neon-xhigh"), neon)

        let hydrogen = ModelPricing.rates(for: "gemini-4-hydrogen")
        XCTAssertNotNil(hydrogen)
        XCTAssertEqual(ModelPricing.rates(for: "gemini-4-hydrogen-medium"), hydrogen)
        XCTAssertEqual(ModelPricing.rates(for: "gemini-4-hydrogen-low"), hydrogen)

        let opus = ModelPricing.rates(for: "claude-opus-5-5")
        XCTAssertNotNil(opus)
        XCTAssertEqual(ModelPricing.rates(for: "claude-opus-5-5-high"), opus)
    }

    func testAgyTranscriptSniffBillEstimateModelAndLastMessage() throws {
        let file = try writeAgyTranscript()
        XCTAssertTrue(AgyTranscript.isAgyTranscript(path: file.path))
        XCTAssertFalse(GeminiTranscript.isGeminiTranscript(path: file.path))

        // Claude Code line must not sniff as Antigravity
        let claudeFile = tempDir.appendingPathComponent("claude.jsonl")
        try Data(#"{"type":"assistant","timestamp":"2026-12-05T10:00:00Z","message":{"model":"claude-opus-5-5"}}"# .utf8)
            .write(to: claudeFile)
        XCTAssertFalse(AgyTranscript.isAgyTranscript(path: claudeFile.path))

        // Bill: input = 150k ($0.45), cacheRead = 500k ($0.15), output = 15k ($0.225) => $0.825
        let billOutcome = TranscriptBill.read(path: file.path)
        guard case .bill(let bill) = billOutcome else {
            return XCTFail("expected .bill, got \(billOutcome)")
        }
        XCTAssertEqual(bill.sessionId, "ec33ebf9-0cba-4100-8142-c61503f6c587")
        XCTAssertEqual(bill.totalDuration, 60_000)
        XCTAssertEqual(bill.totalCostUSD, 0.825, accuracy: 1e-6)
        let usage = try XCTUnwrap(bill.modelUsage["gemini-4-neon-high"])
        XCTAssertEqual(usage.inputTokens, 150_000)
        XCTAssertEqual(usage.cacheReadInputTokens, 500_000)
        XCTAssertEqual(usage.outputTokens, 15_000)

        // Live estimate matches bill
        let cache = TranscriptEstimateCache()
        let estOutcome = cache.estimate(forTranscriptAt: file.path)
        guard case .estimate(let est) = estOutcome else {
            return XCTFail("expected .estimate, got \(estOutcome)")
        }
        XCTAssertEqual(est.turns, 2)
        XCTAssertEqual(est.costUSD, 0.825, accuracy: 1e-6)
        XCTAssertEqual(est.inTokens, 650_000)
        XCTAssertEqual(est.cacheReadTokens, 500_000)
        XCTAssertEqual(est.outTokens, 15_000)

        // Windowed estimate captures only the first turn
        let fromMs = Int64(TranscriptUsage.parseUTC("2026-12-05T10:00:00Z")!.timeIntervalSince1970 * 1000)
        let toMs = Int64(TranscriptUsage.parseUTC("2026-12-05T10:00:30Z")!.timeIntervalSince1970 * 1000)
        guard case .estimate(let win) = TranscriptEstimateCache.estimate(forTranscriptAt: file.path, from: fromMs, to: toMs) else {
            return XCTFail("expected windowed .estimate")
        }
        XCTAssertEqual(win.turns, 1)
        // 100k * 3 + 200k * 0.3 + 10k * 15 = 0.3 + 0.06 + 0.15 = 0.51
        XCTAssertEqual(win.costUSD, 0.51, accuracy: 1e-6)

        // Model, last message, first timestamp
        XCTAssertEqual(TranscriptModel.read(path: file.path), .model("gemini-4-neon-high"))
        guard case .message(let msg) = TranscriptLastMessage.read(path: file.path) else {
            return XCTFail("expected .message")
        }
        XCTAssertEqual(msg.text, "Fixed and verified with tests.")
        XCTAssertEqual(
            TranscriptEstimateCache.firstTimestamp(ofTranscriptAt: file.path),
            TranscriptUsage.parseUTC("2026-12-05T10:00:00Z")
        )
    }

    func testUsageRollupScansAgyHome() throws {
        _ = try writeAgyTranscript()
        let emptyClaude = tempDir.appendingPathComponent("claude-projects", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyClaude, withIntermediateDirectories: true)
        let rollupFile = tempDir.appendingPathComponent("usage-daily.json")
        let projects = ProjectStore(url: tempDir.appendingPathComponent("projects.json"))
        let utc = TimeZone(identifier: "UTC")!

        let rollup = UsageRollup(
            file: rollupFile,
            transcriptsRoot: emptyClaude,
            agyHome: tempDir,
            projects: projects,
            zone: utc
        )
        let report = rollup.refresh()
        XCTAssertEqual(report.scanned, 1)
        XCTAssertEqual(report.read, 1)

        let day = DayKey("2026-12-05")!
        let daily = rollup.daily(from: day, to: day)
        XCTAssertEqual(daily.totals.sessions, 1)
        XCTAssertEqual(daily.totals.costUSD, 0.825, accuracy: 1e-6)
        XCTAssertEqual(daily.models.first?.model, "gemini-4-neon-high")
        XCTAssertEqual(daily.models.first?.name, "Gemini 4 Neon · High")
    }

    func testAgentJoinParsesAgyCamelCaseAndExpandsTilde() {
        let join = AgentJoin.parse([
            "conversationId": "abc-123",
            "transcriptPath": "~/.gemini/antigravity-cli/brain/abc-123/.system_generated/logs/transcript.jsonl",
        ])
        XCTAssertEqual(join?.sessionID, "abc-123")
        XCTAssertEqual(
            join?.transcriptPath,
            FileManager.default.homeDirectoryForCurrentUser.path
                + "/.gemini/antigravity-cli/brain/abc-123/.system_generated/logs/transcript.jsonl"
        )
    }

    func testAgyHooksJSONStructure() throws {
        let json = AgentHooks.agyHooksJSON()
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let kitterm = try XCTUnwrap(root["kitterm"] as? [String: Any])
        XCTAssertNotNil(kitterm["SessionStart"])
        XCTAssertNotNil(kitterm["PreInvocation"])
        XCTAssertNotNil(kitterm["PreToolUse"])
        XCTAssertNotNil(kitterm["Stop"])
        XCTAssertTrue(json.contains("kitterm hooks relay"))
    }
}
