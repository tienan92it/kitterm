#if canImport(Darwin)
import CryptoKit
import Darwin
#else
import Crypto
import Glibc
#endif
import Foundation

/// Reads a Gemini CLI session transcript (`~/.gemini/tmp/<project>/chats/session-*.jsonl`
/// or legacy `.json`) into the shapes kitterm's daemon and CLI already speak:
/// `TranscriptBill`, `TranscriptEstimate`, `TranscriptUsage`, `TranscriptModel`,
/// and `TranscriptLastMessage`.
///
/// ## On-disk layout (verified against Gemini CLI 0.71.1)
///
/// Each JSONL session file begins with a metadata object:
///
///     {"sessionId":"...","projectHash":"...","startTime":"...","lastUpdated":"...","kind":"main","directories":["/path"]}
///
/// Followed by append-only event lines:
/// - `{"id":"...","timestamp":"...","type":"user","content":[...]}`
/// - `{"id":"...","timestamp":"...","type":"gemini","content":...,"model":"gemini-...","tokens":{"input":N,"output":N,"cached":N,"thoughts":N,"tool":N,"total":N}}`
/// - `{"$set":{"lastUpdated":"..."}}`
///
/// Gemini CLI's `ChatRecordingService.recordMessageTokens` mutates the last
/// `gemini` message and re-appends it with the same `id`, so deduplicating by
/// `id` (latest line wins) gives the exact token count per turn without
/// double-counting.
///
/// In Gemini's `usageMetadata`, `input` (`promptTokenCount`) includes `cached`
/// (`cachedContentTokenCount`), and `thoughts` (`thoughtsTokenCount`) is billed
/// at the output token rate. Non-cached input is therefore `max(0, input - cached)`,
/// `cacheRead` is `cached`, and billable output is `output + thoughts`.
public enum GeminiTranscript {
    public struct Tokens: Equatable, Sendable {
        public var input: Int
        public var output: Int
        public var cached: Int
        public var thoughts: Int
        public var tool: Int
        public var total: Int

        /// Non-cached prompt tokens (`promptTokenCount - cachedContentTokenCount`).
        public var uncachedInput: Int { max(0, input - cached) }
        /// Output plus thinking tokens, both billed at the output rate.
        public var billableOutput: Int { output + thoughts }
    }

    public struct Message: Equatable, Sendable {
        public var id: String
        public var timestamp: Date?
        public var timestampText: String?
        public var model: String?
        public var text: String?
        public var tokens: Tokens?
    }

    public struct Summary: Equatable, Sendable {
        public var sessionId: String?
        public var projectHash: String?
        public var cwd: String?
        public var startTime: Date?
        public var lastUpdated: Date?
        public var messages: [Message]
    }

    // MARK: - Format detection

    /// Fast sniff of the start of `path`: true when the file is a Gemini CLI
    /// JSONL or JSON transcript rather than a Claude Code JSONL transcript.
    public static func isGeminiTranscript(path: String) -> Bool {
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
        return isGeminiPrefix(buffer[0..<n])
    }

    /// True when the first JSON object of `prefix` carries Gemini CLI's
    /// metadata or message markers (`projectHash`, `type == "session_metadata"`,
    /// or `type == "gemini"`).
    public static func isGeminiPrefix(_ prefix: ArraySlice<UInt8>) -> Bool {
        let newline = UInt8(ascii: "\n")
        let firstLine: ArraySlice<UInt8>
        if let end = prefix.firstIndex(of: newline) {
            firstLine = prefix[prefix.startIndex..<end]
        } else {
            firstLine = prefix
        }
        if let object = try? JSONSerialization.jsonObject(with: Data(firstLine)) as? [String: Any] {
            return isGeminiHeaderObject(object)
        }
        // Legacy multi-line `.json` conversation file: look for `"projectHash"`
        // and `"sessionId"` near the opening brace.
        let text = String(decoding: prefix, as: UTF8.self)
        return text.contains("\"projectHash\"") && text.contains("\"sessionId\"")
    }

    private static func isGeminiHeaderObject(_ object: [String: Any]) -> Bool {
        if object["projectHash"] is String { return true }
        if let type = object["type"] as? String, type == "session_metadata" || type == "gemini" {
            return true
        }
        return false
    }

    // MARK: - Reading

    /// Parse a Gemini CLI JSONL (or legacy JSON) transcript at `path`.
    /// Returns nil when the file cannot be opened or is not a Gemini transcript.
    public static func read(path: String) -> Summary? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return parse(data: data)
    }

    /// Pure parser over the bytes of a Gemini CLI transcript (JSONL or legacy JSON).
    public static func parse(data: Data) -> Summary? {
        guard !data.isEmpty else { return nil }
        let bytes = Array(data)
        // Legacy single-object JSON conversation (`{ sessionId, projectHash, messages: [...] }`).
        if let whole = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let rawMessages = whole["messages"] as? [[String: Any]],
           isGeminiHeaderObject(whole) {
            var summary = Summary(
                sessionId: whole["sessionId"] as? String,
                projectHash: whole["projectHash"] as? String,
                cwd: (whole["directories"] as? [String])?.first,
                startTime: (whole["startTime"] as? String).flatMap(TranscriptUsage.parseUTC),
                lastUpdated: (whole["lastUpdated"] as? String).flatMap(TranscriptUsage.parseUTC),
                messages: []
            )
            var byId: [String: Int] = [:]
            for (idx, object) in rawMessages.enumerated() {
                ingestMessage(object, fallbackIndex: idx, into: &summary, byId: &byId)
            }
            return summary
        }

        // JSONL stream format (Gemini CLI 0.71+).
        var summary = Summary(sessionId: nil, projectHash: nil, cwd: nil, startTime: nil, lastUpdated: nil, messages: [])
        var recognized = false
        var byId: [String: Int] = [:]
        var lineIndex = 0
        for rawLine in bytes.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            lineIndex += 1
            guard let object = try? JSONSerialization.jsonObject(with: Data(rawLine)) as? [String: Any] else {
                continue
            }
            if let set = object["$set"] as? [String: Any] {
                if let updated = (set["lastUpdated"] as? String).flatMap(TranscriptUsage.parseUTC) {
                    summary.lastUpdated = maxDate(summary.lastUpdated, updated)
                }
                if summary.cwd == nil, let dirs = set["directories"] as? [String], let first = dirs.first {
                    summary.cwd = first
                }
                continue
            }
            if object["projectHash"] is String || (object["type"] as? String) == "session_metadata" {
                recognized = true
                if summary.sessionId == nil { summary.sessionId = object["sessionId"] as? String }
                if summary.projectHash == nil { summary.projectHash = object["projectHash"] as? String }
                if summary.cwd == nil, let dirs = object["directories"] as? [String], let first = dirs.first {
                    summary.cwd = first
                }
                if let start = (object["startTime"] as? String).flatMap(TranscriptUsage.parseUTC) {
                    summary.startTime = minDate(summary.startTime, start)
                }
                if let updated = (object["lastUpdated"] as? String).flatMap(TranscriptUsage.parseUTC) {
                    summary.lastUpdated = maxDate(summary.lastUpdated, updated)
                }
                continue
            }
            if let type = object["type"] as? String {
                if type == "gemini" { recognized = true }
                if let stamp = (object["timestamp"] as? String).flatMap(TranscriptUsage.parseUTC) {
                    summary.startTime = minDate(summary.startTime, stamp)
                    summary.lastUpdated = maxDate(summary.lastUpdated, stamp)
                }
                if type == "gemini" {
                    ingestMessage(object, fallbackIndex: lineIndex, into: &summary, byId: &byId)
                }
            }
        }
        return recognized ? summary : nil
    }

    private static func ingestMessage(
        _ object: [String: Any], fallbackIndex: Int, into summary: inout Summary, byId: inout [String: Int]
    ) {
        guard (object["type"] as? String) == "gemini" else { return }
        let id = (object["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "line-\(fallbackIndex)"
        let timestampText = object["timestamp"] as? String
        let timestamp = timestampText.flatMap(TranscriptUsage.parseUTC)
        if let timestamp {
            summary.startTime = minDate(summary.startTime, timestamp)
            summary.lastUpdated = maxDate(summary.lastUpdated, timestamp)
        }
        let model = (object["model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let text = extractText(from: object["content"])
        let tokens = parseTokens(object["tokens"] as? [String: Any])

        if let existingIndex = byId[id] {
            var current = summary.messages[existingIndex]
            if let timestamp { current.timestamp = timestamp; current.timestampText = timestampText }
            if let model { current.model = model }
            if let text, !text.isEmpty { current.text = text }
            if let tokens { current.tokens = tokens }
            summary.messages[existingIndex] = current
        } else {
            byId[id] = summary.messages.count
            summary.messages.append(Message(
                id: id, timestamp: timestamp, timestampText: timestampText,
                model: model, text: text, tokens: tokens
            ))
        }
    }

    private static func parseTokens(_ dict: [String: Any]?) -> Tokens? {
        guard let dict else { return nil }
        let input = dict["input"] as? Int ?? 0
        let output = dict["output"] as? Int ?? 0
        let cached = dict["cached"] as? Int ?? 0
        let thoughts = dict["thoughts"] as? Int ?? 0
        let tool = dict["tool"] as? Int ?? 0
        let total = dict["total"] as? Int ?? (input + output + thoughts + tool)
        guard input > 0 || output > 0 || cached > 0 || thoughts > 0 || tool > 0 || total > 0 else { return nil }
        return Tokens(input: input, output: output, cached: cached, thoughts: thoughts, tool: tool, total: total)
    }

    /// Extract human-readable assistant text from Gemini's `content` field
    /// (either a plain string or an array of `{"text": "..."}` parts).
    static func extractText(from content: Any?) -> String? {
        if let string = content as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let parts = content as? [[String: Any]] {
            let joined = parts
                .compactMap { $0["text"] as? String }
                .joined(separator: "\n\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : joined
        }
        return nil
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

    /// Build a `TranscriptBill` from a parsed Gemini transcript, pricing turns
    /// with `ModelPricing`. Models without a rate still contribute their tokens
    /// with `costUSD = 0` and set `hasUnknownModelCost = true`.
    public static func bill(from summary: Summary) -> TranscriptBill {
        var perModel: [String: TranscriptBill.ModelUsage] = [:]
        var totalCost = 0.0
        var unknownCost = false
        for message in summary.messages {
            guard let tokens = message.tokens else { continue }
            let model = message.model ?? "gemini"
            var usage = perModel[model] ?? TranscriptBill.ModelUsage(
                inputTokens: 0, outputTokens: 0, thinkingTokens: 0,
                cacheReadInputTokens: 0, cacheCreationInputTokens: 0, costUSD: 0
            )
            usage.inputTokens += tokens.uncachedInput
            usage.outputTokens += tokens.billableOutput
            usage.thinkingTokens += tokens.thoughts
            usage.cacheReadInputTokens += tokens.cached
            if let rates = ModelPricing.rates(for: model) {
                let delta = rates.cost(
                    input: tokens.uncachedInput,
                    cacheWrite5m: 0,
                    cacheWrite1h: 0,
                    cacheRead: tokens.cached,
                    output: tokens.billableOutput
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

    /// Build a `TranscriptEstimate.Outcome` for a Gemini transcript, optionally
    /// restricted to turns stamped within `[from, to]` (epoch milliseconds).
    public static func estimate(
        path: String, from: Int64? = nil, to: Int64? = nil, now: Date = Date()
    ) -> TranscriptEstimate.Outcome {
        guard let summary = read(path: path) else {
            return .unreadable("cannot read Gemini transcript \(path)")
        }
        var perModel: [String: TranscriptEstimate.ModelUsage] = [:]
        var unpriced: Set<String> = []
        var totalCost = 0.0
        var turns = 0
        var startTime: Int64?
        for message in summary.messages {
            guard let tokens = message.tokens else { continue }
            let stamp = message.timestamp.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
            if let to {
                guard let stamp, stamp <= to else { continue }
            }
            if let from, let stamp, stamp < from { continue }
            let model = message.model ?? "gemini"
            var share = perModel[model] ?? TranscriptEstimate.ModelUsage(
                inputTokens: 0, outputTokens: 0, cacheReadInputTokens: 0,
                cacheCreationInputTokens: 0, cacheCreation1hInputTokens: 0, costUSD: 0, turns: 0
            )
            share.inputTokens += tokens.uncachedInput
            share.outputTokens += tokens.billableOutput
            share.cacheReadInputTokens += tokens.cached
            share.turns += 1
            if let rates = ModelPricing.rates(for: model) {
                let delta = rates.cost(
                    input: tokens.uncachedInput,
                    cacheWrite5m: 0,
                    cacheWrite1h: 0,
                    cacheRead: tokens.cached,
                    output: tokens.billableOutput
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

    /// Build a `TranscriptUsage` (for `UsageRollup`) from a Gemini transcript.
    public static func usage(path: String, cwdFallback: String?, zone: TimeZone) -> TranscriptUsage {
        guard let summary = read(path: path) else {
            return TranscriptUsage(
                sessionId: nil, cwd: cwdFallback, days: [:],
                bill: .unreadable("cannot read Gemini transcript \(path)"), skippedLines: 0
            )
        }
        var days: [String: TokenCounts] = [:]
        for message in summary.messages {
            guard let tokens = message.tokens, let instant = message.timestamp ?? summary.startTime else { continue }
            let counts = TokenCounts(
                input: tokens.uncachedInput,
                output: tokens.billableOutput,
                cacheCreation: 0,
                cacheRead: tokens.cached,
                requests: 1
            )
            days[DayKey(instant, in: zone).description, default: .zero] += counts
        }
        let billOutcome: TranscriptBill.Outcome = summary.messages.contains(where: { $0.tokens != nil })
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

    /// The model of the last `gemini` message in `path`.
    public static func lastModel(path: String) -> TranscriptModel.Outcome {
        guard let summary = read(path: path) else {
            return .unreadable("cannot read Gemini transcript \(path)")
        }
        for message in summary.messages.reversed() {
            if let model = message.model, !model.isEmpty {
                return .model(model)
            }
        }
        return .none
    }

    /// The last non-empty assistant text in `path`.
    public static func lastMessage(path: String, maxCharacters: Int = TranscriptLastMessage.maxCharacters) -> TranscriptLastMessage.Outcome {
        guard let summary = read(path: path) else {
            return .unreadable("cannot read Gemini transcript \(path)")
        }
        for message in summary.messages.reversed() {
            guard let text = message.text, !text.isEmpty else { continue }
            let truncated = text.count > maxCharacters
            return .message(TranscriptLastMessage.Message(
                text: truncated ? String(text.prefix(maxCharacters)) : text,
                timestamp: message.timestampText,
                truncated: truncated,
                path: path
            ))
        }
        return .none
    }

    /// The earliest timestamp (`startTime` on metadata, else first message `timestamp`).
    public static func firstTimestamp(path: String) -> Date? {
        read(path: path)?.startTime
    }

    // MARK: - Project registry (`~/.gemini/projects.json`)

    /// Maps each project directory slug (and SHA-256 hash of each path) under
    /// `<geminiHome>/tmp/` back to its real project path, as recorded in
    /// `<geminiHome>/projects.json` (`{"projects": {"/abs/path": "slug"}}`).
    public static func projectsMap(geminiHome: URL) -> [String: String] {
        let file = geminiHome.appendingPathComponent("projects.json")
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let projects = object["projects"] as? [String: String]
        else { return [:] }
        var map: [String: String] = [:]
        for (path, slug) in projects {
            map[slug] = path
            let hash = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
            map[hash] = path
        }
        return map
    }
}
