import Foundation

/// The session logs Claude Code writes on this machine: a JSONL file per
/// session, and one per subagent in a folder beside it, each only ever
/// appended to.
enum ClaudeCodeLogs {
    struct File: Sendable {
        /// A path, not a URL: each URL holds on to the file's cached metadata,
        /// megabytes across the thousands of logs a scan lists.
        let path: String
        let size: Int64
        let modifiedAt: Date
    }

    /// Where Claude Code keeps its files: `~/.claude`, or `~/.config/claude`
    /// where it follows the XDG layout.
    private static var configDirectories: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [home.appendingPathComponent(".config/claude"), home.appendingPathComponent(".claude")]
    }

    /// Where Claude Code saves long tool output beside a session's log. It holds
    /// no logs, and most of the files under `projects/`.
    private static let toolResultsFolder = "tool-results"

    private static let fileKeys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]

    /// Every log written to at or after `since`. A log only grows, so one last
    /// written before then holds nothing from after it. Most logs on disk are
    /// that old, and skipping them unread is what keeps a scan quick.
    static func files(modifiedSince since: Date) -> [File] {
        var files: [File] = []
        for directory in Self.configDirectories {
            guard let enumerator = FileManager.default.enumerator(
                at: directory.appendingPathComponent("projects"),
                includingPropertiesForKeys: Array(Self.fileKeys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants])
            else { continue }

            // Drained per entry: a tree of tens of thousands of files otherwise
            // piles up tens of megabytes of URLs before the caller's pool drains.
            while autoreleasepool(invoking: {
                guard let url = enumerator.nextObject() as? URL else { return false }
                if url.lastPathComponent == Self.toolResultsFolder {
                    enumerator.skipDescendants()
                } else if url.pathExtension.lowercased() == "jsonl",
                          let file = Self.file(at: url), file.modifiedAt >= since
                {
                    files.append(file)
                }
                return true
            }) {}
        }
        return files
    }

    /// Passes `body` each complete line of a log from `offset` on, without its
    /// newline; the line is only valid during the call. Returns where the last
    /// complete line ends, to carry on from as the log grows.
    ///
    /// Logs run to gigabytes. One buffer holds a stretch at a time, growing only
    /// for a line longer than it: a new one per read would leave the allocator
    /// holding hundreds of megabytes of freed ones.
    static func readLines(ofLogAt path: String, from offset: Int64, _ body: (Data) -> Void) throws -> Int64 {
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { throw AppPaths.posixError() }
        defer { close(descriptor) }
        guard lseek(descriptor, off_t(offset), SEEK_SET) >= 0 else { throw AppPaths.posixError() }

        var capacity = 1 << 18
        var buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 1)
        defer { buffer.deallocate() }
        var filled = 0
        var end = offset
        while true {
            let count = read(descriptor, buffer + filled, capacity - filled)
            guard count >= 0 else { throw AppPaths.posixError() }
            guard count > 0 else { return end }

            var lineStart = 0
            var searchStart = filled
            filled += count
            autoreleasepool {
                while let newline = memchr(buffer + searchStart, Int32(UInt8(ascii: "\n")), filled - searchStart) {
                    let lineEnd = buffer.distance(to: newline)
                    body(Data(bytesNoCopy: buffer + lineStart, count: lineEnd - lineStart, deallocator: .none))
                    lineStart = lineEnd + 1
                    searchStart = lineStart
                }
            }
            end += Int64(lineStart)
            filled -= lineStart
            memmove(buffer, buffer + lineStart, filled)

            if filled == capacity {
                let larger = UnsafeMutableRawPointer.allocate(byteCount: capacity * 2, alignment: 1)
                larger.copyMemory(from: buffer, byteCount: filled)
                buffer.deallocate()
                buffer = larger
                capacity *= 2
            }
        }
    }

    /// The logs of the sessions running now. While a session runs, Claude Code
    /// keeps an entry for it in `sessions/` naming its process and the session
    /// it's on, whose log sits in the folder for its working directory.
    static func runningSessionLogs() -> [File] {
        var logs: [File] = []
        for directory in Self.configDirectories {
            let registry = directory.appendingPathComponent("sessions")
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: registry, includingPropertiesForKeys: nil)
            else { continue }
            let sessionIds = entries
                .filter { $0.pathExtension == "json" }
                .compactMap { url -> String? in
                    guard let data = try? Data(contentsOf: url),
                          let entry = try? JSONDecoder().decode(SessionEntry.self, from: data),
                          Self.isRunning(pid: entry.pid)
                    else { return nil }
                    return entry.sessionId
                }
            guard !sessionIds.isEmpty else { continue }
            // Found by name rather than by rebuilding the folder's name from the
            // working directory, which Claude Code shortens past a length.
            let projects = (try? FileManager.default.contentsOfDirectory(
                at: directory.appendingPathComponent("projects"), includingPropertiesForKeys: nil)) ?? []
            for sessionId in sessionIds {
                let log = projects.lazy
                    .compactMap { Self.file(at: $0.appendingPathComponent("\(sessionId).jsonl")) }
                    .first
                if let log { logs.append(log) }
            }
        }
        return logs
    }

    private struct SessionEntry: Decodable {
        let pid: Int32
        let sessionId: String
    }

    private static func isRunning(pid: Int32) -> Bool {
        // A pid of 0 or below would ask after a whole process group.
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    private static func file(at url: URL) -> File? {
        guard let values = try? url.resourceValues(forKeys: Self.fileKeys),
              values.isRegularFile == true,
              let size = values.fileSize, size > 0,
              let modifiedAt = values.contentModificationDate
        else { return nil }
        return File(path: url.path, size: Int64(size), modifiedAt: modifiedAt)
    }

    private static let timestampWithFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    /// Log timestamps are ISO 8601 in UTC, normally with milliseconds.
    static func date(fromTimestamp timestamp: String) -> Date? {
        if let date = try? Date(timestamp, strategy: Self.timestampWithFraction) {
            return date
        }
        return try? Date(timestamp, strategy: .iso8601)
    }
}
