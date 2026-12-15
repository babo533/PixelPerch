import Foundation
import SessionCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Curated 8-bit color themes that recolor a crew character's fur/feathers/outfit
/// while preserving crisp pixel outlines and readability on dark notch & light surfaces.
public enum CharacterColorTheme: String, CaseIterable, Codable, Equatable, Hashable, Identifiable, Sendable {
    case classic
    case midnight
    case sakura
    case mint
    case amber
    case arctic

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .classic: return "Classic"
        case .midnight: return "Midnight"
        case .sakura: return "Sakura"
        case .mint: return "Mint"
        case .amber: return "Amber"
        case .arctic: return "Arctic"
        }
    }

    /// Swatch preview hex color for UI selectors.
    public var swatchHex: UInt32 {
        switch self {
        case .classic: return 0xFD8B44
        case .midnight: return 0x5B7CFA
        case .sakura: return 0xF78FB3
        case .mint: return 0x52D1A0
        case .amber: return 0xF5B041
        case .arctic: return 0x9BD4F5
        }
    }
}

/// Crisp pixel-art accessories stamped at each character's exact head/eye anchor.
public enum CharacterAccessory: String, CaseIterable, Codable, Equatable, Hashable, Identifiable, Sendable {
    case none
    case crown
    case beanie
    case shades
    case headphones
    case halo
    case bow

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: return "None"
        case .crown: return "Crown"
        case .beanie: return "Beanie"
        case .shades: return "Shades"
        case .headphones: return "Headphones"
        case .halo: return "Halo"
        case .bow: return "Bow"
        }
    }
}

/// Cosmetic customization for a single Classic Crew character.
/// Purely local, privacy-safe preferences (no prompts, commands, or network sync).
public struct CharacterCustomization: Codable, Equatable, Hashable, Sendable {
    public static let maxNicknameLength = 20
    public static let `default` = CharacterCustomization()

    public var theme: CharacterColorTheme
    public var accessory: CharacterAccessory
    public var nickname: String?

    public init(
        theme: CharacterColorTheme = .classic,
        accessory: CharacterAccessory = .none,
        nickname: String? = nil
    ) {
        self.theme = theme
        self.accessory = accessory
        self.nickname = Self.sanitizeNickname(nickname)
    }

    public static func sanitizeNickname(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(maxNicknameLength))
    }

    public func resolvedName(for character: ClassicCrewSprites.CharacterID) -> String {
        Self.sanitizeNickname(nickname) ?? character.displayName
    }

    public var isDefault: Bool {
        theme == .classic && accessory == .none && Self.sanitizeNickname(nickname) == nil
    }
}

/// Full local customization profile across all Classic Crew characters.
public struct CrewCustomizationProfile: Codable, Equatable, Hashable, Sendable {
    public var characters: [String: CharacterCustomization]

    public init(characters: [String: CharacterCustomization] = [:]) {
        self.characters = characters
    }

    public func customization(for character: ClassicCrewSprites.CharacterID) -> CharacterCustomization {
        characters[character.rawValue] ?? .default
    }

    public func customization(forCharacterId rawId: String) -> CharacterCustomization {
        customization(for: ClassicCrewSprites.CharacterID.from(characterId: rawId))
    }

    public func displayName(for character: ClassicCrewSprites.CharacterID) -> String {
        customization(for: character).resolvedName(for: character)
    }

    public func displayName(forCharacterId rawId: String) -> String {
        let character = ClassicCrewSprites.CharacterID.from(characterId: rawId)
        return displayName(for: character)
    }

    public mutating func set(
        _ customization: CharacterCustomization,
        for character: ClassicCrewSprites.CharacterID
    ) {
        let normalized = CharacterCustomization(
            theme: customization.theme,
            accessory: customization.accessory,
            nickname: customization.nickname
        )
        if normalized.isDefault {
            characters.removeValue(forKey: character.rawValue)
        } else {
            characters[character.rawValue] = normalized
        }
    }

    public mutating func reset(character: ClassicCrewSprites.CharacterID) {
        characters.removeValue(forKey: character.rawValue)
    }

    public mutating func resetAll() {
        characters.removeAll()
    }
}

/// Persists `CrewCustomizationProfile` locally in `crew-customization.json` (mode `0600`)
/// inside the private Pixel Perch data directory using atomic POSIX `O_CREAT | O_EXCL` writes.
public struct CrewCustomizationStore: Sendable {
    public let directoryURL: URL

    public init(directoryURL: URL = LocalEventJournal.defaultDataDirectory()) {
        self.directoryURL = directoryURL
    }

    public var fileURL: URL {
        directoryURL.appendingPathComponent("crew-customization.json")
    }

    public func load() -> CrewCustomizationProfile {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(CrewCustomizationProfile.self, from: data)
        else {
            return CrewCustomizationProfile()
        }
        return decoded
    }

    public func save(_ profile: CrewCustomizationProfile) throws {
        try ensurePrivateDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(profile)
        try atomicWritePrivate(data, to: fileURL)
    }

    private func ensurePrivateDirectory() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directoryURL.path) {
            try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directoryURL.path)
    }

    private func atomicWritePrivate(_ data: Data, to destinationURL: URL) throws {
        let tempURL = directoryURL.appendingPathComponent(".crew-customization.tmp.\(UUID().uuidString)")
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
            let err = errno
            _ = unlink(tempURL.path)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
    }
}
