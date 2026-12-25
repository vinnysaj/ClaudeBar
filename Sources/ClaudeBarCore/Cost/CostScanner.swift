import Foundation
#if canImport(os)
import os
#endif

public struct ScanProgress: Sendable, Codable {
    public let scannedFiles: Int
    public let totalFiles: Int
    public let isComplete: Bool

    public var fraction: Double {
        guard self.totalFiles > 0 else { return 0 }
        return Double(self.scannedFiles) / Double(self.totalFiles)
    }
}

final class CostScanner: Sendable {
    static let shared = CostScanner()

    fileprivate static let logger = Logger(subsystem: "net.vinnysaj.ClaudeBar", category: "cost")

    private let progressContinuation: AsyncStream<ScanProgress>.Continuation
    let progressStream: AsyncStream<ScanProgress>

    private init() {
        let (stream, continuation) = AsyncStream<ScanProgress>.makeStream()
        self.progressStream = stream
        self.progressContinuation = continuation
    }

    private func reportProgress(scanned: Int, total: Int, isComplete: Bool) {
        self.progressContinuation.yield(ScanProgress(scannedFiles: scanned, totalFiles: total, isComplete: isComplete))
    }

    /// The tokens Claude Code logged over the last 30 days. Reads only what the
    /// logs have gained since the last scan; the cache holds the rest.
    func scan() -> LoggedTokens {
        let calendar = Calendar.current
        let windowStart = CostSnapshot.windowStart(now: Date(), calendar: calendar)
        let files = ClaudeCodeLogs.files(modifiedSince: windowStart)

        var cache = CostCache.load(version: CostCache.version(timeZone: calendar.timeZone))
        let paths = Set(files.map(\.path))
        let cachedCount = cache.logs.count
        cache.logs = cache.logs.filter { paths.contains($0.key) }

        let grown = files.filter { $0.size != cache.logs[$0.path]?.readTo }
        self.reportProgress(scanned: 0, total: grown.count, isComplete: false)
        var seenMessages: Set<Int> = []
        for (index, file) in grown.enumerated() {
            do {
                cache.logs[file.path] = try (cache.logs[file.path] ?? ScannedLog())
                    .caughtUp(with: file, since: windowStart, calendar: calendar, seenMessages: &seenMessages)
            } catch {
                // Whatever was read of it before still counts; the next scan tries again.
                Self.logger.error("Reading a session log failed: \(String(describing: error), privacy: .public)")
            }
            if (index + 1) % 50 == 0 {
                self.reportProgress(scanned: index + 1, total: grown.count, isComplete: false)
            }
        }
        if !grown.isEmpty || cache.logs.count != cachedCount {
            cache.save()
        }
        self.reportProgress(scanned: grown.count, total: grown.count, isComplete: true)

        return cache.logs.values.reduce(into: LoggedTokens()) { $0.add($1.tokens) }
    }
}

// MARK: - Tokens

/// Tokens by the hour and model they were logged under. Held rather than their
/// cost so that new rates reprice them without reading the logs again.
struct LoggedTokens: Codable, Equatable {
    struct Source: Codable, Hashable {
        /// Where the local clock hour starts in the time zone the logs were scanned in.
        let hour: Date
        /// The model as the log names it.
        let model: String
        let isFast: Bool

        private enum CodingKeys: String, CodingKey {
            case hour = "h"
            case model = "m"
            case isFast = "f"
        }
    }

    private(set) var countsBySource: [Source: TokenCounts] = [:]

    mutating func add(_ counts: TokenCounts, from source: Source) {
        self.countsBySource[source, default: TokenCounts()].add(counts)
    }

    mutating func add(_ other: LoggedTokens) {
        for (source, counts) in other.countsBySource {
            self.add(counts, from: source)
        }
    }

    mutating func removeHours(before start: Date) {
        self.countsBySource = self.countsBySource.filter { $0.key.hour >= start }
    }
}

/// Tokens split into the five tiers they're billed in.
struct TokenCounts: Codable, Equatable {
    var input = 0
    var cacheWrite5m = 0
    var cacheWrite1h = 0
    var cacheRead = 0
    var output = 0

    var total: Int { self.input + self.cacheWrite5m + self.cacheWrite1h + self.cacheRead + self.output }

    mutating func add(_ other: TokenCounts) {
        self.input += other.input
        self.cacheWrite5m += other.cacheWrite5m
        self.cacheWrite1h += other.cacheWrite1h
        self.cacheRead += other.cacheRead
        self.output += other.output
    }

    private enum CodingKeys: String, CodingKey {
        case input = "i"
        case cacheWrite5m = "w5"
        case cacheWrite1h = "w1"
        case cacheRead = "r"
        case output = "o"
    }
}

// MARK: - Logs

/// What has been read of one log so far.
struct ScannedLog: Codable {
    /// Where the last complete line read ends.
    private(set) var readTo: Int64 = 0
    /// The last message counted. Claude Code logs a message once per content
    /// block, usage repeated, so its next line may be in the log's next stretch.
    private var lastMessage: String?
    private(set) var tokens = LoggedTokens()

    private static let assistantType = Data(#""type":"assistant""#.utf8)

    /// This log read on to its end, with hours before `start` dropped.
    /// `seenMessages` spans the logs of one scan: a forked session starts with a
    /// copy of its parent's messages.
    func caughtUp(
        with file: ClaudeCodeLogs.File, since start: Date, calendar: Calendar,
        seenMessages: inout Set<Int>) throws -> ScannedLog
    {
        // A log that shrank was rewritten.
        var log = file.size < self.readTo ? ScannedLog() : self
        log.tokens.removeHours(before: start)

        let decoder = JSONDecoder()
        var unreadableLines = 0
        log.readTo = try ClaudeCodeLogs.readLines(ofLogAt: file.path, from: log.readTo) { line in
            guard line.range(of: Self.assistantType) != nil else { return }
            do {
                let reply = try decoder.decode(LoggedReply.self, from: line)
                log.count(reply, since: start, calendar: calendar, seenMessages: &seenMessages)
            } catch {
                unreadableLines += 1
            }
        }
        if unreadableLines > 0 {
            CostScanner.logger.error("Skipped \(unreadableLines, privacy: .public) unreadable lines in a session log")
        }
        return log
    }

    private mutating func count(
        _ reply: LoggedReply, since start: Date, calendar: Calendar, seenMessages: inout Set<Int>)
    {
        // Assistant messages Claude Code writes itself (error notices and the
        // like) carry `<synthetic>` in place of a model. Nothing reached the API.
        guard let model = reply.message.model, model != "<synthetic>",
              let usage = reply.message.usage,
              let loggedAt = ClaudeCodeLogs.date(fromTimestamp: reply.timestamp), loggedAt >= start,
              let hour = calendar.dateInterval(of: .hour, for: loggedAt)?.start
        else { return }

        if let messageId = reply.message.id, let requestId = reply.requestId {
            let message = "\(messageId):\(requestId)"
            guard message != self.lastMessage else { return }
            self.lastMessage = message
            guard seenMessages.insert(message.hashValue).inserted else { return }
        }

        let counts = usage.counts
        guard counts.total > 0 else { return }
        self.tokens.add(counts, from: .init(hour: hour, model: model, isFast: usage.speed == "fast"))
    }
}

/// The parts of a logged assistant message that say what it cost.
private struct LoggedReply: Decodable {
    let timestamp: String
    let requestId: String?
    let message: Message

    struct Message: Decodable {
        let id: String?
        let model: String?
        let usage: Usage?
    }

    struct Usage: Decodable {
        let inputTokens: Int?
        let outputTokens: Int?
        let cacheReadTokens: Int?
        let cacheWriteTokens: Int?
        let cacheWritesByLifetime: CacheWrites?
        /// Fast mode is recorded here, not in the model's name.
        let speed: String?

        var counts: TokenCounts {
            // Cache writes bill by how long they last. Any not marked as lasting an
            // hour, as in older logs without the breakdown, bill at the 5-minute rate.
            let lastingAnHour = self.cacheWritesByLifetime?.oneHourTokens ?? 0
            return TokenCounts(
                input: self.inputTokens ?? 0,
                cacheWrite5m: max(0, (self.cacheWriteTokens ?? 0) - lastingAnHour),
                cacheWrite1h: lastingAnHour,
                cacheRead: self.cacheReadTokens ?? 0,
                output: self.outputTokens ?? 0)
        }

        private enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
            case cacheReadTokens = "cache_read_input_tokens"
            case cacheWriteTokens = "cache_creation_input_tokens"
            case cacheWritesByLifetime = "cache_creation"
            case speed
        }
    }

    struct CacheWrites: Decodable {
        let oneHourTokens: Int?

        private enum CodingKeys: String, CodingKey {
            case oneHourTokens = "ephemeral_1h_input_tokens"
        }
    }
}

// MARK: - Cache

/// What has been read of every log in the window, so a scan reads only what's new.
struct CostCache: Codable {
    /// Bump when the shape of what's cached changes, so an old file is discarded
    /// rather than decoded into the new types.
    private static let schemaVersion = 5

    /// The hours cached were cut in this time zone, so another one discards them.
    static func version(timeZone: TimeZone) -> String {
        "\(Self.schemaVersion):\(timeZone.identifier)"
    }

    let version: String
    /// By path.
    var logs: [String: ScannedLog] = [:]

    private static var cacheURL: URL {
        AppPaths.caches.appendingPathComponent("cost-cache.json")
    }

    static func load(version: String) -> CostCache {
        let url = Self.cacheURL
        let empty = CostCache(version: version)
        guard FileManager.default.fileExists(atPath: url.path) else { return empty }
        do {
            let cache = try JSONDecoder().decode(CostCache.self, from: Data(contentsOf: url))
            return cache.version == version ? cache : empty
        } catch {
            // An earlier version's cache, usually; the logs still hold everything in it.
            CostScanner.logger.notice("Cost cache unreadable, rescanning: \(String(describing: error), privacy: .public)")
            return empty
        }
    }

    func save() {
        let url = Self.cacheURL
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(self).write(to: url, options: .atomic)
        } catch {
            CostScanner.logger.error("Saving the cost cache failed: \(String(describing: error), privacy: .public)")
        }
    }
}
