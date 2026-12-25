import Foundation
import Testing
@testable import ClaudeBarCore

/// A line for one content block of an assistant message, cut down to the fields
/// that matter. Its usage is the whole message's, as Claude Code logs it.
private func block(of message: String, at timestamp: String, input: Int, padding: Int = 0) -> String {
    let content = String(repeating: "x", count: padding)
    return #"{"message":{"id":"\#(message)","model":"claude-opus-5-5","content":"\#(content)","usage":{"input_tokens":\#(input)}},"requestId":"req_\#(message)","type":"assistant","timestamp":"\#(timestamp)"}"#
}

/// Reads a log on disk the way scans do: `append` is Claude Code writing to it,
/// `scan` a scan catching up.
@Suite("Reading logs as they grow")
final class ScannedLogTests {
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jsonl")
    private let calendar: Calendar
    private let windowStart: Date
    private var log = ScannedLog()

    init() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        self.calendar = calendar
        self.windowStart = try Date("2026-11-01T00:00:00Z", strategy: .iso8601)
        try Data().write(to: self.url)
    }

    deinit {
        try? FileManager.default.removeItem(at: self.url)
    }

    private func append(_ text: String) throws {
        let handle = try FileHandle(forWritingTo: self.url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    /// Scans the log and returns the input tokens counted in it so far.
    private func scan(since start: Date? = nil, seenMessages: Set<Int> = []) throws -> Int {
        let size = try #require(try FileManager.default.attributesOfItem(atPath: self.url.path)[.size] as? Int64)
        var seenMessages = seenMessages
        self.log = try self.log.caughtUp(
            with: .init(path: self.url.path, size: size, modifiedAt: .distantPast),
            since: start ?? self.windowStart, calendar: self.calendar, seenMessages: &seenMessages)
        return self.log.tokens.countsBySource.values.reduce(0) { $0 + $1.input }
    }

    @Test("A message whose blocks land on both sides of a scan counts once")
    func messageSplitAcrossScans() throws {
        try self.append(block(of: "a", at: "2026-11-12T10:00:00.000Z", input: 1) + "\n")
        #expect(try self.scan() == 1)

        try self.append(block(of: "a", at: "2026-11-12T10:00:01.000Z", input: 1) + "\n")
        try self.append(block(of: "b", at: "2026-11-12T10:00:02.000Z", input: 20) + "\n")
        #expect(try self.scan() == 21)
    }

    @Test("A line caught half-written counts once it is whole")
    func halfWrittenLine() throws {
        let line = block(of: "b", at: "2026-11-12T10:00:02.000Z", input: 20)
        try self.append(block(of: "a", at: "2026-11-12T10:00:00.000Z", input: 1) + "\n" + line.prefix(60))
        #expect(try self.scan() == 1)

        try self.append(line.dropFirst(60) + "\n")
        #expect(try self.scan() == 21)
    }

    @Test("Lines longer than the read buffer count along with the ones around them")
    func linesLongerThanTheBuffer() throws {
        for (message, input, padding) in [("a", 1, 0), ("b", 20, 700_000), ("c", 300, 0), ("d", 4_000, 300_000)] {
            try self.append(
                block(of: message, at: "2026-11-12T10:00:00.000Z", input: input, padding: padding) + "\n")
        }
        #expect(try self.scan() == 4_321)
    }

    @Test("A log rewritten shorter is read afresh")
    func rewrittenLog() throws {
        try self.append(block(of: "a", at: "2026-11-12T10:00:00.000Z", input: 1) + "\n")
        try self.append(block(of: "b", at: "2026-11-12T10:00:01.000Z", input: 20) + "\n")
        #expect(try self.scan() == 21)

        try Data((block(of: "c", at: "2026-11-12T10:00:02.000Z", input: 300) + "\n").utf8).write(to: self.url)
        #expect(try self.scan() == 300)
    }

    @Test("Hours fall out as the window moves past them, whether or not they were counted")
    func hoursLeaveTheWindow() throws {
        try self.append(block(of: "a", at: "2026-10-31T23:59:59.000Z", input: 1) + "\n")
        try self.append(block(of: "b", at: "2026-11-01T00:00:00.000Z", input: 20) + "\n")
        try self.append(block(of: "c", at: "2026-11-02T00:00:00.000Z", input: 300) + "\n")
        #expect(try self.scan() == 320)
        #expect(try self.scan(since: self.windowStart.addingTimeInterval(24 * 60 * 60)) == 300)
    }

    @Test("Messages a forked session copied from its parent count once")
    func forkedSession() throws {
        try self.append(block(of: "a", at: "2026-11-12T10:00:00.000Z", input: 1) + "\n")
        try self.append(block(of: "b", at: "2026-11-12T10:00:01.000Z", input: 20) + "\n")
        #expect(try self.scan(seenMessages: ["a:req_a".hashValue]) == 20)
    }

    @Test("Cache writes not marked as lasting an hour bill at the 5-minute rate")
    func cacheWriteLifetimes() throws {
        try self.append(
            #"{"message":{"id":"a","model":"claude-opus-5-5","usage":{"cache_creation_input_tokens":1000,"cache_creation":{"ephemeral_1h_input_tokens":300}}},"requestId":"r","type":"assistant","timestamp":"2026-11-12T10:00:00.000Z"}"# + "\n")
        _ = try self.scan()
        #expect(self.log.tokens.countsBySource.values.map(\.cacheWrite5m) == [700])
        #expect(self.log.tokens.countsBySource.values.map(\.cacheWrite1h) == [300])
    }
}
