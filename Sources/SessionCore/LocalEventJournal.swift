import Foundation
#if canImport(Darwin)
import Darwin
#elseif os(Linux)
import Glibc
#endif

/// Private local JSONL event journal so short-lived hook helpers can deliver events promptly
/// even when the shelf UI is offline, and state survives app restarts cleanly.
/// Uses POSIX `O_APPEND` writes for concurrency safety, `0700`/`0600` permissions, and automatic compaction.
public struct LocalEventJournal: Sendable {
    public let directoryURL: URL
    public let eventsFileURL: URL
    public let maxStoredEvents: Int

    public init(
        directoryURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        maxStoredEvents: Int = 2000
    ) {
        let dir = directoryURL ?? Self.defaultDataDirectory(environment: environment)
        self.directoryURL = dir
        self.eventsFileURL = dir.appendingPathComponent("events.jsonl")
        self.maxStoredEvents = max(100, maxStoredEvents)
    }

    public static func resolvedHomeDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let home = environment["HOME"], !home.isEmpty {
            return URL(fileURLWithPath: home, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    public static func defaultDataDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = environment["PIXEL_PERCH_DATA_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let home = resolvedHomeDirectory(environment: environment)
        #if os(macOS)
        return home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("PixelPerch", isDirectory: true)
        #else
        return home
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("share", isDirectory: true)
            .appendingPathComponent("pixel-perch", isDirectory: true)
        #endif
    }

    /// Appends a single privacy-safe `SessionEvent` using POSIX `O_APPEND` (atomic for parallel hooks)
    /// with private `0700`/`0600` permissions and automatic compaction when the journal grows large.
    public func append(_ event: SessionEvent) throws {
        try ensurePrivateDirectory()

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var lineData = try encoder.encode(event)
        lineData.append(0x0A) // newline

        let fd = open(eventsFileURL.path, O_WRONLY | O_CREAT | O_APPEND, mode_t(0o600))
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { _ = close(fd) }

        try lineData.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let written = write(fd, base.advanced(by: totalWritten), rawBuffer.count - totalWritten)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                totalWritten += written
            }
        }

        _ = fchmod(fd, mode_t(0o600))

        // Auto-compact if file size suggests we have significantly exceeded `maxStoredEvents`.
        if let attrs = try? FileManager.default.attributesOfItem(atPath: eventsFileURL.path),
           let size = (attrs[.size] as? NSNumber)?.intValue,
           size > maxStoredEvents * 512 {
            try? compact()
        }
    }

    /// Loads stored events, skipping any malformed/partial lines safely so a crashed write never breaks startup.
    public func loadEvents() -> [SessionEvent] {
        guard let data = try? Data(contentsOf: eventsFileURL), !data.isEmpty else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let lines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
        let bounded = lines.suffix(maxStoredEvents)
        var events: [SessionEvent] = []
        events.reserveCapacity(bounded.count)

        for slice in bounded {
            if let event = try? decoder.decode(SessionEvent.self, from: Data(slice)) {
                events.append(event)
            }
        }
        return events
    }

    /// Replays all persisted events into a `SessionStore`.
    public func replay(into store: SessionStore) async -> Int {
        let events = loadEvents()
        var applied = 0
        for event in events {
            if await store.apply(event) {
                applied += 1
            }
        }
        return applied
    }

    /// Compacts the journal atomically to at most `maxStoredEvents` entries.
    public func compact() throws {
        let events = loadEvents()
        try ensurePrivateDirectory()

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        var payload = Data()
        for event in events.suffix(maxStoredEvents) {
            payload.append(try encoder.encode(event))
            payload.append(0x0A)
        }

        let tempURL = directoryURL.appendingPathComponent(".events.jsonl.tmp.\(UUID().uuidString)")
        try payload.write(to: tempURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: tempURL.path)
        if FileManager.default.fileExists(atPath: eventsFileURL.path) {
            if rename(tempURL.path, eventsFileURL.path) != 0 {
                try? FileManager.default.removeItem(at: tempURL)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } else {
            try FileManager.default.moveItem(at: tempURL, to: eventsFileURL)
        }
    }

    public func clear() throws {
        if FileManager.default.fileExists(atPath: eventsFileURL.path) {
            try FileManager.default.removeItem(at: eventsFileURL)
        }
    }

    private func ensurePrivateDirectory() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directoryURL.path) {
            try fm.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        } else {
            try? fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))], ofItemAtPath: directoryURL.path)
        }
    }
}
