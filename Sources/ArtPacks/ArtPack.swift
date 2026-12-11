import Foundation
import SessionCore

/// Manifest format for bundled and community-created Pixel Perch character & habitat art packs.
/// Packs are purely declarative local artwork (no scripts, no session data access).
public struct ArtPackManifest: Codable, Equatable, Sendable {
    public struct AnimationSequence: Codable, Equatable, Sendable {
        public let row: Int
        public let frameCount: Int
        public let frameDurationMs: Int

        public init(row: Int, frameCount: Int, frameDurationMs: Int) {
            self.row = row
            self.frameCount = frameCount
            self.frameDurationMs = frameDurationMs
        }
    }

    public let packId: String
    public let formatVersion: String
    public let name: String
    public let author: String?
    public let spriteSheet: String
    public let frameWidth: Int
    public let frameHeight: Int
    public let animations: [String: AnimationSequence]

    public init(
        packId: String,
        formatVersion: String,
        name: String,
        author: String? = nil,
        spriteSheet: String,
        frameWidth: Int,
        frameHeight: Int,
        animations: [String: AnimationSequence]
    ) {
        self.packId = packId
        self.formatVersion = formatVersion
        self.name = name
        self.author = author
        self.spriteSheet = spriteSheet
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
        self.animations = animations
    }
}

public enum ArtPackError: Error, LocalizedError, Sendable, Equatable {
    case unreadableManifest(String)
    case invalidJSON(String)
    case unsupportedMajorVersion(found: String, supportedMajor: Int)
    case invalidPackId(String)
    case unsafeSpritePath(String)
    case missingSpriteSheet(String)
    case invalidSpriteImage(String)
    case invalidFrameDimensions(String)
    case missingRequiredAnimation(String)
    case frameOutOfBounds(animation: String, detail: String)

    public var errorDescription: String? {
        switch self {
        case let .unreadableManifest(path):
            return "Could not read art pack manifest at \(path)."
        case let .invalidJSON(reason):
            return "Invalid art pack manifest (\(reason))."
        case let .unsupportedMajorVersion(found, supportedMajor):
            return "Art pack formatVersion '\(found)' is not supported (this version of Pixel Perch supports format v\(supportedMajor).x). Update Pixel Perch or choose another pack."
        case let .invalidPackId(id):
            return "Invalid art pack ID '\(id)'. Use lowercase letters, digits, hyphens, or underscores."
        case let .unsafeSpritePath(path):
            return "Rejected unsafe spriteSheet path '\(path)'. Paths must stay inside the pack directory."
        case let .missingSpriteSheet(path):
            return "Sprite sheet file not found at \(path)."
        case let .invalidSpriteImage(reason):
            return "Invalid sprite sheet image: \(reason)."
        case let .invalidFrameDimensions(reason):
            return "Invalid frame dimensions: \(reason)."
        case let .missingRequiredAnimation(name):
            return "Art pack is missing required animation sequence '\(name)'."
        case let .frameOutOfBounds(animation, detail):
            return "Animation '\(animation)' exceeds sprite sheet bounds (\(detail))."
        }
    }
}

public struct LoadedArtPack: Equatable, Sendable {
    public let manifest: ArtPackManifest
    public let isBuiltIn: Bool
    public let spriteSheetURL: URL?
    public let imageWidth: Int
    public let imageHeight: Int
    public let fallbackReason: String?

    public init(
        manifest: ArtPackManifest,
        isBuiltIn: Bool,
        spriteSheetURL: URL?,
        imageWidth: Int,
        imageHeight: Int,
        fallbackReason: String? = nil
    ) {
        self.manifest = manifest
        self.isBuiltIn = isBuiltIn
        self.spriteSheetURL = spriteSheetURL
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.fallbackReason = fallbackReason
    }
}

/// Validates and loads community or bundled art packs, falling back cleanly to the built-in
/// 8-bit character pack whenever a custom pack is missing, malformed, or incompatible.
public struct ArtPackLoader: Sendable {
    public static let supportedMajorVersion = 1
    public static let requiredAnimations: [CharacterAnimationState] = [.idle, .typing, .alert]
    public static let maxSpriteDimension = 4096

    public static let builtInPack = LoadedArtPack(
        manifest: ArtPackManifest(
            packId: "pixel-perch-classic",
            formatVersion: "1.0",
            name: "Classic Crew (Pip, Moss, Fig, Sunny)",
            author: "Pixel Perch",
            spriteSheet: "builtin://classic-crew.png",
            frameWidth: ClassicCrewSprites.spriteWidth,
            frameHeight: ClassicCrewSprites.spriteHeight,
            animations: [
                "idle": .init(row: 0, frameCount: 2, frameDurationMs: 650),
                "typing": .init(row: 1, frameCount: 4, frameDurationMs: 180),
                "alert": .init(row: 2, frameCount: 2, frameDurationMs: 500),
                "celebrate": .init(row: 3, frameCount: 4, frameDurationMs: 200),
                "sleeping": .init(row: 4, frameCount: 2, frameDurationMs: 900)
            ]
        ),
        isBuiltIn: true,
        spriteSheetURL: nil,
        imageWidth: ClassicCrewSprites.spriteWidth * 4,
        imageHeight: ClassicCrewSprites.spriteHeight * 5
    )

    public init() {}

    /// Strictly validates an art pack directory containing `manifest.json` and its local sprite sheet.
    public func loadStrict(from directory: URL) throws -> LoadedArtPack {
        let packRoot = directory.resolvingSymlinksInPath().standardizedFileURL
        let manifestURL = packRoot.appendingPathComponent("manifest.json")

        guard let data = try? Data(contentsOf: manifestURL) else {
            throw ArtPackError.unreadableManifest(manifestURL.path)
        }

        let manifest: ArtPackManifest
        do {
            // JSONDecoder naturally allows unknown optional fields for forward compatibility!
            manifest = try JSONDecoder().decode(ArtPackManifest.self, from: data)
        } catch let decodingError as DecodingError {
            throw ArtPackError.invalidJSON(Self.describeDecodingError(decodingError))
        } catch {
            throw ArtPackError.invalidJSON(error.localizedDescription)
        }

        try validateVersion(manifest.formatVersion)
        try validatePackId(manifest.packId)

        guard manifest.frameWidth >= 8, manifest.frameWidth <= 512,
              manifest.frameHeight >= 8, manifest.frameHeight <= 512
        else {
            throw ArtPackError.invalidFrameDimensions("frameWidth and frameHeight must be between 8 and 512 pixels")
        }

        // Reject absolute paths, traversal (`..`), and symlink escapes outside packRoot.
        let spritePath = manifest.spriteSheet
        guard !spritePath.isEmpty,
              !spritePath.hasPrefix("/"),
              !spritePath.hasPrefix("~"),
              !spritePath.contains("..")
        else {
            throw ArtPackError.unsafeSpritePath(spritePath)
        }

        let candidateURL = packRoot.appendingPathComponent(spritePath).standardizedFileURL
        let resolvedURL = candidateURL.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = packRoot.path.hasSuffix("/") ? packRoot.path : packRoot.path + "/"
        guard resolvedURL.path.hasPrefix(rootPrefix) else {
            throw ArtPackError.unsafeSpritePath(spritePath)
        }

        guard FileManager.default.fileExists(atPath: resolvedURL.path) else {
            throw ArtPackError.missingSpriteSheet(resolvedURL.path)
        }

        let (imgWidth, imgHeight) = try inspectImageDimensions(at: resolvedURL)
        guard imgWidth > 0, imgHeight > 0,
              imgWidth <= Self.maxSpriteDimension,
              imgHeight <= Self.maxSpriteDimension
        else {
            throw ArtPackError.invalidSpriteImage("dimensions \(imgWidth)x\(imgHeight) exceed allowed limit (\(Self.maxSpriteDimension)px)")
        }

        for req in Self.requiredAnimations {
            guard manifest.animations[req.rawValue] != nil else {
                throw ArtPackError.missingRequiredAnimation(req.rawValue)
            }
        }

        for (animName, seq) in manifest.animations {
            guard seq.row >= 0, seq.frameCount > 0, seq.frameDurationMs >= 30 else {
                throw ArtPackError.frameOutOfBounds(
                    animation: animName,
                    detail: "row must be >= 0, frameCount > 0, and frameDurationMs >= 30"
                )
            }
            let requiredWidth = seq.frameCount * manifest.frameWidth
            let requiredHeight = (seq.row + 1) * manifest.frameHeight
            if requiredWidth > imgWidth || requiredHeight > imgHeight {
                throw ArtPackError.frameOutOfBounds(
                    animation: animName,
                    detail: "needs \(requiredWidth)x\(requiredHeight)px but sprite sheet is \(imgWidth)x\(imgHeight)px"
                )
            }
        }

        return LoadedArtPack(
            manifest: manifest,
            isBuiltIn: false,
            spriteSheetURL: resolvedURL,
            imageWidth: imgWidth,
            imageHeight: imgHeight
        )
    }

    /// Loads a pack with guaranteed fallback to the built-in pack, preserving user settings
    /// and surfacing the exact validation message when fallback occurs.
    public func loadWithFallback(from directory: URL?) -> LoadedArtPack {
        guard let directory else { return Self.builtInPack }
        do {
            return try loadStrict(from: directory)
        } catch {
            return LoadedArtPack(
                manifest: Self.builtInPack.manifest,
                isBuiltIn: true,
                spriteSheetURL: nil,
                imageWidth: Self.builtInPack.imageWidth,
                imageHeight: Self.builtInPack.imageHeight,
                fallbackReason: error.localizedDescription
            )
        }
    }

    private func validateVersion(_ version: String) throws {
        let parts = version.split(separator: ".")
        guard let majorStr = parts.first,
              let major = Int(majorStr),
              major == Self.supportedMajorVersion
        else {
            throw ArtPackError.unsupportedMajorVersion(found: version, supportedMajor: Self.supportedMajorVersion)
        }
    }

    private func validatePackId(_ id: String) throws {
        guard !id.isEmpty, id.count <= 64,
              id.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-" || $0 == "_") })
        else {
            throw ArtPackError.invalidPackId(id)
        }
    }

    /// Reads PNG or GIF dimensions directly from the binary header without executing external code or GUI frameworks.
    private func inspectImageDimensions(at url: URL) throws -> (Int, Int) {
        guard let data = try? Data(contentsOf: url), data.count >= 24 else {
            throw ArtPackError.invalidSpriteImage("file is too small to be a valid PNG or GIF")
        }
        let bytes = [UInt8](data.prefix(24))

        // PNG magic: 89 50 4E 47 0D 0A 1A 0A, IHDR width at 16..19, height at 20..23 (big-endian)
        let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        if Array(bytes[0..<8]) == pngMagic {
            let width = (Int(bytes[16]) << 24) | (Int(bytes[17]) << 16) | (Int(bytes[18]) << 8) | Int(bytes[19])
            let height = (Int(bytes[20]) << 24) | (Int(bytes[21]) << 16) | (Int(bytes[22]) << 8) | Int(bytes[23])
            return (width, height)
        }

        // GIF87a / GIF89a magic: width at 6..7, height at 8..9 (little-endian)
        if bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x38,
           (bytes[4] == 0x37 || bytes[4] == 0x39), bytes[5] == 0x61 {
            let width = Int(bytes[6]) | (Int(bytes[7]) << 8)
            let height = Int(bytes[8]) | (Int(bytes[9]) << 8)
            return (width, height)
        }

        throw ArtPackError.invalidSpriteImage("only PNG and GIF sprite sheets are supported")
    }

    private static func describeDecodingError(_ error: DecodingError) -> String {
        func formatPath(_ path: [CodingKey]) -> String {
            let parts = path.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }
            return parts.isEmpty ? "manifest root" : parts.joined(separator: ".")
        }

        switch error {
        case let .keyNotFound(key, context):
            let parent = formatPath(context.codingPath)
            return "missing required field '\(key.stringValue)' in \(parent)"
        case let .typeMismatch(type, context):
            let field = formatPath(context.codingPath)
            return "field '\(field)' has wrong type (expected \(type))"
        case let .valueNotFound(type, context):
            let field = formatPath(context.codingPath)
            return "field '\(field)' cannot be null (expected \(type))"
        case let .dataCorrupted(context):
            let field = formatPath(context.codingPath)
            return "invalid JSON near \(field): \(context.debugDescription)"
        @unknown default:
            return error.localizedDescription
        }
    }
}
