#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// Reads an Antigravity CLI (`agy`) conversation transcript
/// (`~/.gemini/antigravity-cli/brain/<conversationId>/.system_generated/logs/transcript.jsonl`)
/// into the shapes kitterm's daemon and CLI already speak: `TranscriptBill`,
/// `TranscriptEstimate`, `TranscriptUsage`, `TranscriptModel`, and
/// `TranscriptLastMessage`.
///
/// ## On-disk layout (verified against Antigravity CLI 1.5.25)
///
/// Each JSONL line is one trajectory step with `step_index`, `type`, `status`,
/// and `created_at` (UTC ISO-8601):
///
/// - `{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"...","content":"..."}`
/// - `{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"...","model":"gemini-4-neon-high","input_tokens":18141,"cache_read_tokens":0,"output_tokens":447,"thinking":"...","content":"..."}`
///
/// `input_tokens` is already non-cached prompt tokens (separate from
/// `cache_read_tokens`), and `output_tokens` is total billable output tokens
/// (including thinking tokens).
public enum AgyTranscript {
    public struct Tokens: Equatable, Sendable {
        /// Non-cached prompt tokens.
        public var input: Int
        /// Cached prompt tokens read.
        public var cacheRead: Int
        /// Output tokens (including thinking tokens).
        public var output: Int
    }

    public struct Turn: Equatable, Sendable {
        public var stepIndex: Int
        public var timestamp: Date?
        public var timestampText: String?
        public var model: String?
        public var text: String?
        public var tokens: Tokens?
    }

    public struct Summary: Equatable, Sendable {
        public var sessionId: String?
        public var cwd: String?
        public var startTime: Date?
        public var lastUpdated: Date?
        public var turns: [Turn]
    }

    // MARK: - Format detection

    /// Fast sniff of the start of `path`: true when the file is an Antigravity
    /// trajectory `transcript.jsonl` rather than a Claude Code or Gemini CLI transcript.
    public static func isAgyTranscript(path: String) -> Bool {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let n = buffer.withUnsafeMutableBytes { raw -> Int in
            #if canImport(Darwin)
            return Darwin.read(fd, raw.baseAddress, raw.count)
            #else
            return Glibc.read(fd, raw.baseAddress, raw.count)
            #endif
        }
        guard n > 0 else { return false }
        return isAgyPrefix(buffer[0..<n])
    }

    /// True when the first JSON line of `prefix` carries Antigravity's
    /// trajectory step markers (`step_index` integer, `created_at` string, and `type` string).
    public static func isAgyPrefix(_ prefix: ArraySlice<UInt8>) -> Bool {
        let newline = UInt8(ascii: "\n")
        let firstLine: ArraySlice<UInt8>
        if let end = prefix.firstIndex(of: newline) {
            firstLine = prefix[prefix.startIndex..<end]
        } else {
            firstLine = prefix
        }
        guard let object = try? JSONSerialization.jsonObject(with: Data(firstLine)) as? [String: Any] else {
            return false
        }
        return isAgyStepObject(object)
    }

    private static func isAgyStepObject(_ object: [String: Any]) -> Bool {
        guard object["step_index"] is Int,
              object["created_at"] is String,
              object["type"] is String
        else { return false }
        return true
    }

    /// Extract `<conversationId>` from `.../brain/<conversationId>/.system_generated/logs/transcript.jsonl`.
    public static func sessionId(fromPath path: String) -> String? {
        let parts = URL(fileURLWithPath: path).pathComponents
        if let brainIndex = parts.lastIndex(of: "brain"), brainIndex + 1 < parts.count {
            let candidate = parts[brainIndex + 1]
            if !candidate.isEmpty, candidate != ".system_generated" {
                return candidate
            }
        }
        return nil
    }

    // MARK: - Reading

    /// Parse an Antigravity `transcript.jsonl` at `path`.
    /// Returns nil when the file cannot be opened or is not an Antigravity transcript.
    public static func read(path: String) -> Summary? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return parse(data: data, path: path)
    }

    /// Pure parser over the bytes of an Antigravity `transcript.jsonl`.
    public static func parse(data: Data, path: String? = nil) -> Summary? {
        guard !data.isEmpty else { return nil }
        let bytes = Array(data)
        var summary = Summary(
            sessionId: path.flatMap(sessionId(fromPath:)),
            cwd: nil,
            startTime: nil,
            lastUpdated: nil,
            turns: []
        )
        var recognized = false
        var byStep: [Int: Int] = [:]
        for rawLine in bytes.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(rawLine)) as? [String: Any] else {
                continue
            }
            if isAgyStepObject(object) {
                recognized = true
            }
            if summary.cwd == nil {
                if let cwd = object["cwd"] as? String, cwd.hasPrefix("/") {
                    summary.cwd = cwd
                } else if let workspaces = object["workspace_paths"] as? [String],
                          let first = workspaces.first, first.hasPrefix("/") {
                    summary.cwd = first
                }
            }
            let timestampText = object["created_at"] as? String
            let timestamp = timestampText.flatMap(TranscriptUsage.parseUTC)
            if let timestamp {
                summary.startTime = minDate(summary.startTime, timestamp)
                summary.lastUpdated = maxDate(summary.lastUpdated, timestamp)
            }
            guard (object["type"] as? String) == "PLANNER_RESPONSE",
                  let stepIndex = object["step_index"] as? Int
            else { continue }
            let model = (object["model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let text = (object["content"] as? String)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .flatMap { $0.isEmpty ? nil : $0 }
            let input = object["input_tokens"] as? Int ?? 0
            let cacheRead = object["cache_read_tokens"] as? Int ?? 0
            let output = object["output_tokens"] as? Int ?? 0
            let tokens: Tokens? = (input > 0 || cacheRead > 0 || output > 0)
                ? Tokens(input: input, cacheRead: cacheRead, output: output)
                : nil

            if let existing = byStep[stepIndex] {
                var current = summary.turns[existing]
                if let timestamp { current.timestamp = timestamp; current.timestampText = timestampText }
                if let model { current.model = model }
                if let text { current.text = text }
                if let tokens { current.tokens = tokens }
                summary.turns[existing] = current
            } else {
                byStep[stepIndex] = summary.turns.count
                summary.turns.append(Turn(
                    stepIndex: stepIndex,
                    timestamp: timestamp,
                    timestampText: timestampText,
                    model: model,
                    text: text,
                    tokens: tokens
                ))
            }
        }
        return recognized ? summary : nil
    }

    private static func minDate(_ a: Date?, _ b: Date) -> Date {
        guard let a else { return b }
        return min(a, b)
    }

    private static func maxDate(_ a: Date?, _ b: Date) -> Date {
        guard let a else { return b }
        return max(a, b)
    }

    // MARK: - Adapters to kitterm domain types

    /// Build a `TranscriptBill` from a parsed Antigravity transcript, pricing
    /// turns with `ModelPricing`. Models without a rate still contribute their
    /// tokens with `costUSD = 0` and set `hasUnknownModelCost = true`.
    public static func bill(from summary: Summary) -> TranscriptBill {
        var perModel: [String: TranscriptBill.ModelUsage] = [:]
        var totalCost = 0.0
        var unknownCost = false
        for turn in summary.turns {
            guard let tokens = turn.tokens else { continue }
            let model = turn.model ?? "antigravity"
            var usage = perModel[model] ?? TranscriptBill.ModelUsage(
                inputTokens: 0, outputTokens: 0, thinkingTokens: 0,
                cacheReadInputTokens: 0, cacheCreationInputTokens: 0, costUSD: 0
            )
            usage.inputTokens += tokens.input
            usage.outputTokens += tokens.output
            usage.cacheReadInputTokens += tokens.cacheRead
            if let rates = ModelPricing.rates(for: model) {
                let delta = rates.cost(
                    input: tokens.input,
                    cacheWrite5m: 0,
                    cacheWrite1h: 0,
                    cacheRead: tokens.cacheRead,
                    output: tokens.output
                )
                usage.costUSD += delta
                totalCost += delta
            } else {
                unknownCost = true
            }
            perModel[model] = usage
        }
        let durationMs: Int
        if let start = summary.startTime, let end = summary.lastUpdated, end >= start {
            durationMs = Int((end.timeIntervalSince(start) * 1000).rounded())
        } else {
            durationMs = 0
        }
        let startMs = summary.startTime.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
        return TranscriptBill(
            sessionId: summary.sessionId,
            totalCostUSD: totalCost,
            totalDuration: durationMs,
            totalAPIDuration: 0,
            totalAPIDurationWithoutRetries: nil,
            totalToolDuration: nil,
            totalLinesAdded: 0,
            totalLinesRemoved: 0,
            startTime: startMs,
            modelUsage: perModel,
            hasUnknownModelCost: unknownCost ? true : nil
        )
    }

    /// Build a `TranscriptEstimate.Outcome` for an Antigravity transcript,
    /// optionally restricted to turns stamped within `[from, to]` (epoch milliseconds).
    public static func estimate(
        path: String, from: Int64? = nil, to: Int64? = nil, now: Date = Date()
    ) -> TranscriptEstimate.Outcome {
        guard let summary = read(path: path) else {
            return .unreadable("cannot read Antigravity transcript \(path)")
        }
        var perModel: [String: TranscriptEstimate.ModelUsage] = [:]
        var unpriced: Set<String> = []
        var totalCost = 0.0
        var turns = 0
        var startTime: Int64?
        for turn in summary.turns {
            guard let tokens = turn.tokens else { continue }
            let stamp = turn.timestamp.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
            if let to {
                guard let stamp, stamp <= to else { continue }
            }
            if let from, let stamp, stamp < from { continue }
            let model = turn.model ?? "antigravity"
            var share = perModel[model] ?? TranscriptEstimate.ModelUsage(
                inputTokens: 0, outputTokens: 0, cacheReadInputTokens: 0,
                cacheCreationInputTokens: 0, cacheCreation1hInputTokens: 0, costUSD: 0, turns: 0
            )
            share.inputTokens += tokens.input
            share.outputTokens += tokens.output
            share.cacheReadInputTokens += tokens.cacheRead
            share.turns += 1
            if let rates = ModelPricing.rates(for: model) {
                let delta = rates.cost(
                    input: tokens.input,
                    cacheWrite5m: 0,
                    cacheWrite1h: 0,
                    cacheRead: tokens.cacheRead,
                    output: tokens.output
                )
                share.costUSD += delta
                totalCost += delta
            } else {
                unpriced.insert(model)
            }
            perModel[model] = share
            turns += 1
            if let stamp { startTime = min(startTime ?? stamp, stamp) }
        }
        guard turns > 0 else { return .noEstimate(.noTurns) }
        let rows = perModel.values
        return .estimate(TranscriptEstimate(
            costUSD: totalCost,
            modelUsage: perModel,
            inTokens: rows.reduce(0) { $0 + $1.inputTokens + $1.cacheCreationInputTokens + $1.cacheReadInputTokens },
            cacheReadTokens: rows.reduce(0) { $0 + $1.cacheReadInputTokens },
            outTokens: rows.reduce(0) { $0 + $1.outputTokens },
            turns: turns,
            subagentFiles: 0,
            asOf: Int64((now.timeIntervalSince1970 * 1000).rounded()),
            startTime: startTime ?? summary.startTime.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) },
            unpricedModels: unpriced.sorted()
        ))
    }

    /// Build a `TranscriptUsage` (for `UsageRollup`) from an Antigravity transcript.
    public static func usage(path: String, cwdFallback: String?, zone: TimeZone) -> TranscriptUsage {
        guard let summary = read(path: path) else {
            return TranscriptUsage(
                sessionId: nil, cwd: cwdFallback, days: [:],
                bill: .unreadable("cannot read Antigravity transcript \(path)"), skippedLines: 0
            )
        }
        var days: [String: TokenCounts] = [:]
        for turn in summary.turns {
            guard let tokens = turn.tokens, let instant = turn.timestamp ?? summary.startTime else { continue }
            let counts = TokenCounts(
                input: tokens.input,
                output: tokens.output,
                cacheCreation: 0,
                cacheRead: tokens.cacheRead,
                requests: 1
            )
            days[DayKey(instant, in: zone).description, default: .zero] += counts
        }
        let billOutcome: TranscriptBill.Outcome = summary.turns.contains(where: { $0.tokens != nil })
            ? .bill(bill(from: summary))
            : .noBill(.noCostStateLine)
        return TranscriptUsage(
            sessionId: summary.sessionId,
            cwd: summary.cwd ?? cwdFallback,
            days: days,
            bill: billOutcome,
            skippedLines: 0
        )
    }

    /// The model of the last `PLANNER_RESPONSE` step in `path`.
    public static func lastModel(path: String) -> TranscriptModel.Outcome {
        guard let summary = read(path: path) else {
            return .unreadable("cannot read Antigravity transcript \(path)")
        }
        for turn in summary.turns.reversed() {
            if let model = turn.model, !model.isEmpty {
                return .model(model)
            }
        }
        return .none
    }

    /// The last non-empty assistant reply text in `path`.
    public static func lastMessage(path: String, maxCharacters: Int = TranscriptLastMessage.maxCharacters) -> TranscriptLastMessage.Outcome {
        guard let summary = read(path: path) else {
            return .unreadable("cannot read Antigravity transcript \(path)")
        }
        for turn in summary.turns.reversed() {
            guard let text = turn.text, !text.isEmpty else { continue }
            let truncated = text.count > maxCharacters
            return .message(TranscriptLastMessage.Message(
                text: truncated ? String(text.prefix(maxCharacters)) : text,
                timestamp: turn.timestampText,
                truncated: truncated,
                path: path
            ))
        }
        return .none
    }

    /// The earliest `created_at` timestamp in `path`.
    public static func firstTimestamp(path: String) -> Date? {
        read(path: path)?.startTime
    }
}
