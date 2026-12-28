import Foundation
#if canImport(Darwin)
import Darwin
#elseif os(Linux)
import Glibc
#endif

/// Private local JSONL event journal so short-lived hook helpers can deliver events promptly
/// even when the shelf UI is offline, and state survives app restarts cleanly.
/// Uses POSIX `O_APPEND` writes for concurrency safety, `0700`/`0600` permissions,
/// sub-second ISO8601 timestamps, and automatic compaction.
public struct LocalEventJournal: Sendable {
    public let directoryURL: URL
    public let eventsFileURL: URL
    public let focusCursorsFileURL: URL
    public let sessionLabelsFileURL: URL
    public let sessionLifecycleFileURL: URL
    public let maxStoredEvents: Int

    public init(
        directoryURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        maxStoredEvents: Int = 2000
    ) {
        let dir = directoryURL ?? Self.defaultDataDirectory(environment: environment)
        self.directoryURL = dir
        self.eventsFileURL = dir.appendingPathComponent("events.jsonl")
        self.focusCursorsFileURL = dir.appendingPathComponent("focus-cursors.json")
        self.sessionLabelsFileURL = dir.appendingPathComponent("session-labels.json")
        self.sessionLifecycleFileURL = dir.appendingPathComponent("session-lifecycle.json")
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

    private final class ISO8601Codec: @unchecked Sendable {
        private let lock = NSLock()
        private let fractional: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f
        }()
        private let basic: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime]
            return f
        }()

        func string(from date: Date) -> String {
            lock.lock()
            defer { lock.unlock() }
            return fractional.string(from: date)
        }

        func date(from string: String) -> Date? {
            lock.lock()
            defer { lock.unlock() }
            return fractional.date(from: string) ?? basic.date(from: string)
        }
    }

    private static let iso8601 = ISO8601Codec()

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, enc in
            var container = enc.singleValueContainer()
            try container.encode(Self.iso8601.string(from: date))
        }
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            let str = try container.decode(String.self)
            if let d = Self.iso8601.date(from: str) { return d }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO8601 date: \(str)")
        }
        return decoder
    }

    /// Appends a single privacy-safe `SessionEvent` using POSIX `O_APPEND` (atomic for parallel hooks)
    /// with private `0700`/`0600` permissions and automatic compaction when the journal grows large.
    public func append(_ event: SessionEvent) throws {
        try ensurePrivateDirectory()

        let encoder = Self.makeEncoder()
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
        let decoder = Self.makeDecoder()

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
            if await store.applyReplay(event) {
                applied += 1
            }
        }
        return applied
    }

    /// Persists a `lastSeenRevision` cursor for a focused session (mode `0600`).
    public func recordFocusCursor(sessionId: String, revision: UInt64) {
        var map = loadFocusCursors()
        map[sessionId] = max(map[sessionId] ?? 0, revision)
        // Bound stored cursors
        if map.count > 256 {
            let sortedKeys = map.keys.sorted()
            for key in sortedKeys.prefix(map.count - 256) {
                map.removeValue(forKey: key)
            }
        }
        guard let data = try? JSONEncoder().encode(map) else { return }
        try? atomicWritePrivate(data, to: focusCursorsFileURL, tempPrefix: "focus-cursors")
    }

    public func loadFocusCursors() -> [String: UInt64] {
        guard let data = try? Data(contentsOf: focusCursorsFileURL),
              let decoded = try? JSONDecoder().decode([String: UInt64].self, from: data)
        else { return [:] }
        return decoded
    }

    /// Persists an optional user-pinned local task label (max 60 chars, mode `0600`) for a session.
    /// Passing `nil` or whitespace clears the label cleanly.
    public func recordSessionLabel(sessionId: String, label: String?) {
        var map = loadSessionLabels()
        let cleaned = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if cleaned.isEmpty {
            map.removeValue(forKey: sessionId)
        } else {
            map[sessionId] = String(cleaned.prefix(60))
        }
        if map.count > 256 {
            let sortedKeys = map.keys.sorted()
            for key in sortedKeys.prefix(map.count - 256) {
                map.removeValue(forKey: key)
            }
        }
        guard let data = try? JSONEncoder().encode(map) else { return }
        try? atomicWritePrivate(data, to: sessionLabelsFileURL, tempPrefix: "session-labels")
    }

    public func loadSessionLabels() -> [String: String] {
        guard let data = try? Data(contentsOf: sessionLabelsFileURL),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return decoded
    }

    /// Persists inbox lifecycle state for a session (mode `0600`, fractional ISO-8601 dates).
    /// Default entries are removed from disk. Bounded at 256 entries, evicting oldest non-pinned
    /// entries first before ever evicting pinned sessions.
    public func recordSessionLifecycle(sessionId: String, state: SessionLifecycleState) {
        var map = loadSessionLifecycles()
        if state.isDefault {
            guard map.removeValue(forKey: sessionId) != nil else { return }
        } else {
            map[sessionId] = state
        }
        if map.count > 256 {
            let ranked = map.sorted { lhs, rhs in
                if lhs.value.pinned != rhs.value.pinned {
                    return !lhs.value.pinned && rhs.value.pinned
                }
                let lDate = lhs.value.updatedAt ?? lhs.value.settledAt ?? lhs.value.snoozedUntil ?? .distantPast
                let rDate = rhs.value.updatedAt ?? rhs.value.settledAt ?? rhs.value.snoozedUntil ?? .distantPast
                if lDate != rDate {
                    return lDate < rDate
                }
                return lhs.key < rhs.key
            }
            for (key, _) in ranked.prefix(map.count - 256) {
                map.removeValue(forKey: key)
            }
        }
        guard let data = try? Self.makeEncoder().encode(map) else { return }
        try? atomicWritePrivate(data, to: sessionLifecycleFileURL, tempPrefix: "session-lifecycle")
    }

    /// Loads persisted session lifecycle metadata, returning `[:]` on missing or corrupt files.
    public func loadSessionLifecycles() -> [String: SessionLifecycleState] {
        guard let data = try? Data(contentsOf: sessionLifecycleFileURL),
              let decoded = try? Self.makeDecoder().decode([String: SessionLifecycleState].self, from: data)
        else { return [:] }
        return decoded
    }

    /// Compacts the journal atomically to at most `maxStoredEvents` entries.
    public func compact() throws {
        let events = loadEvents()
        let encoder = Self.makeEncoder()
        var payload = Data()
        for event in events.suffix(maxStoredEvents) {
            payload.append(try encoder.encode(event))
            payload.append(0x0A)
        }
        try atomicWritePrivate(payload, to: eventsFileURL, tempPrefix: "events.jsonl")
    }

    public func clear() throws {
        if FileManager.default.fileExists(atPath: eventsFileURL.path) {
            try FileManager.default.removeItem(at: eventsFileURL)
        }
        if FileManager.default.fileExists(atPath: focusCursorsFileURL.path) {
            try FileManager.default.removeItem(at: focusCursorsFileURL)
        }
        if FileManager.default.fileExists(atPath: sessionLabelsFileURL.path) {
            try FileManager.default.removeItem(at: sessionLabelsFileURL)
        }
        if FileManager.default.fileExists(atPath: sessionLifecycleFileURL.path) {
            try FileManager.default.removeItem(at: sessionLifecycleFileURL)
        }
    }

    /// Atomically writes `data` to `destinationURL` by creating a `0600` temp file via
    /// POSIX `open(..., O_WRONLY | O_CREAT | O_EXCL, 0o600)` (zero `0644` TOCTOU window)
    /// and swapping it into place with POSIX `rename()`.
    private func atomicWritePrivate(_ data: Data, to destinationURL: URL, tempPrefix: String) throws {
        try ensurePrivateDirectory()
        let tempURL = directoryURL.appendingPathComponent(".\(tempPrefix).tmp.\(UUID().uuidString)")
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        do {
            try data.withUnsafeBytes { rawBuffer in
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
            guard fchmod(fd, mode_t(0o600)) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            _ = close(fd)
        } catch {
            _ = close(fd)
            _ = unlink(tempURL.path)
            throw error
        }

        if rename(tempURL.path, destinationURL.path) != 0 {
            let err = Int(errno)
            _ = unlink(tempURL.path)
            throw NSError(domain: NSPOSIXErrorDomain, code: err)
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
