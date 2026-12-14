import ArtPacks
import Foundation
import Testing

/// Builds a minimal valid PNG header with the specified dimensions for bounds testing.
private func makeMinimalPNG(width: Int, height: Int) -> Data {
    var bytes: [UInt8] = [
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // PNG signature
        0x00, 0x00, 0x00, 0x0D,                         // IHDR length
        0x49, 0x48, 0x44, 0x52                          // "IHDR"
    ]
    bytes.append(UInt8((width >> 24) & 0xFF))
    bytes.append(UInt8((width >> 16) & 0xFF))
    bytes.append(UInt8((width >> 8) & 0xFF))
    bytes.append(UInt8(width & 0xFF))
    bytes.append(UInt8((height >> 24) & 0xFF))
    bytes.append(UInt8((height >> 16) & 0xFF))
    bytes.append(UInt8((height >> 8) & 0xFF))
    bytes.append(UInt8(height & 0xFF))
    bytes.append(contentsOf: [8, 6, 0, 0, 0, 0, 0, 0, 0])
    return Data(bytes)
}

@Test func loadsValidCommunityArtPackAndAllowsUnknownOptionalFields() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("perch-pack-ok-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    try makeMinimalPNG(width: 128, height: 96).write(to: dir.appendingPathComponent("sprites.png"))
    let manifest = """
    {
      "packId": "winter-penguin",
      "formatVersion": "1.2",
      "name": "Winter Penguin",
      "author": "Community",
      "spriteSheet": "sprites.png",
      "frameWidth": 32,
      "frameHeight": 32,
      "futureOptionalBadge": "snowflake",
      "animations": {
        "idle": { "row": 0, "frameCount": 2, "frameDurationMs": 500 },
        "typing": { "row": 1, "frameCount": 4, "frameDurationMs": 150 },
        "alert": { "row": 2, "frameCount": 2, "frameDurationMs": 400 }
      }
    }
    """
    try Data(manifest.utf8).write(to: dir.appendingPathComponent("manifest.json"))

    let pack = try ArtPackLoader().loadStrict(from: dir)
    #expect(pack.manifest.packId == "winter-penguin")
    #expect(pack.isBuiltIn == false)
    #expect(pack.imageWidth == 128)
    #expect(pack.imageHeight == 96)
}

@Test func rejectsUnsupportedMajorVersionPathTraversalAndOutOfBoundsFrames() throws {
    let loader = ArtPackLoader()

    // 1. Unsupported major version
    let v2Dir = FileManager.default.temporaryDirectory.appendingPathComponent("perch-pack-v2-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: v2Dir) }
    try FileManager.default.createDirectory(at: v2Dir, withIntermediateDirectories: true)
    let v2Manifest = """
    {"packId":"future","formatVersion":"2.0","name":"Future","spriteSheet":"s.png","frameWidth":32,"frameHeight":32,"animations":{"idle":{"row":0,"frameCount":1,"frameDurationMs":100},"typing":{"row":0,"frameCount":1,"frameDurationMs":100},"alert":{"row":0,"frameCount":1,"frameDurationMs":100}}}
    """
    try Data(v2Manifest.utf8).write(to: v2Dir.appendingPathComponent("manifest.json"))
    #expect(throws: ArtPackError.unsupportedMajorVersion(found: "2.0", supportedMajor: 1)) {
        _ = try loader.loadStrict(from: v2Dir)
    }

    // 2. Path traversal escape (`../secret.png`)
    let escapeDir = FileManager.default.temporaryDirectory.appendingPathComponent("perch-pack-esc-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: escapeDir) }
    try FileManager.default.createDirectory(at: escapeDir, withIntermediateDirectories: true)
    let escapeManifest = """
    {"packId":"escape","formatVersion":"1.0","name":"Escape","spriteSheet":"../outside.png","frameWidth":32,"frameHeight":32,"animations":{"idle":{"row":0,"frameCount":1,"frameDurationMs":100},"typing":{"row":0,"frameCount":1,"frameDurationMs":100},"alert":{"row":0,"frameCount":1,"frameDurationMs":100}}}
    """
    try Data(escapeManifest.utf8).write(to: escapeDir.appendingPathComponent("manifest.json"))
    #expect(throws: ArtPackError.unsafeSpritePath("../outside.png")) {
        _ = try loader.loadStrict(from: escapeDir)
    }

    // 3. Out-of-bounds sprite sheet frame + guaranteed fallback
    let oobDir = FileManager.default.temporaryDirectory.appendingPathComponent("perch-pack-oob-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: oobDir) }
    try FileManager.default.createDirectory(at: oobDir, withIntermediateDirectories: true)
    try makeMinimalPNG(width: 64, height: 64).write(to: oobDir.appendingPathComponent("tiny.png"))
    let oobManifest = """
    {"packId":"tiny","formatVersion":"1.0","name":"Tiny","spriteSheet":"tiny.png","frameWidth":32,"frameHeight":32,"animations":{"idle":{"row":0,"frameCount":4,"frameDurationMs":100},"typing":{"row":1,"frameCount":1,"frameDurationMs":100},"alert":{"row":2,"frameCount":1,"frameDurationMs":100}}}
    """
    try Data(oobManifest.utf8).write(to: oobDir.appendingPathComponent("manifest.json"))

    let fallback = loader.loadWithFallback(from: oobDir)
    #expect(fallback.isBuiltIn == true)
    #expect(fallback.manifest.packId == ArtPackLoader.builtInPack.manifest.packId)
    #expect(fallback.fallbackReason?.contains("exceeds sprite sheet bounds") == true)
}

@Test func reportsFieldNameOnManifestTypeMismatch() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("perch-pack-type-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let badType = """
    {"packId":"bad","formatVersion":1,"name":"Bad","spriteSheet":"s.png","frameWidth":32,"frameHeight":32,"animations":{}}
    """
    try Data(badType.utf8).write(to: dir.appendingPathComponent("manifest.json"))

    do {
        _ = try ArtPackLoader().loadStrict(from: dir)
        Issue.record("Expected invalidJSON error for numeric formatVersion")
    } catch {
        #expect(error.localizedDescription.contains("formatVersion"))
        #expect(error.localizedDescription.contains("String"))
    }
}

@Test func classicCrewSpritesAndGrassyIslandMatchOfficialDesignSpec() {
    for character in ClassicCrewSprites.CharacterID.allCases {
        let grid = ClassicCrewSprites.sprite(for: character)
        #expect(grid.width == 32)
        #expect(grid.height == 30)
        #expect(grid.pixels.count > 150)
        #expect(grid.pixels.allSatisfy { $0.x >= 0 && $0.x < 32 && $0.y >= 0 && $0.y < 30 })
    }

    // Verify signature colors from Pip, Moss, Fig, Sunny
    #expect(ClassicCrewSprites.sprite(for: .pip).pixels.contains { $0.color == .init(hex: 0xFD8B44) })
    #expect(ClassicCrewSprites.sprite(for: .moss).pixels.contains { $0.color == .init(hex: 0xFA6C58) })
    #expect(ClassicCrewSprites.sprite(for: .fig).pixels.contains { $0.color == .init(hex: 0xB8A0EB) })
    #expect(ClassicCrewSprites.sprite(for: .sunny).pixels.contains { $0.color == .init(hex: 0xFFCE4F) })

    // Verify 176x17 grassy island platform
    let island = ClassicCrewSprites.grassyIsland()
    #expect(island.width == 176)
    #expect(island.height == 17)
    #expect(island.pixels.count > 2000)
    #expect(island.pixels.contains { $0.color == .init(hex: 0xC0EA80) })
    #expect(island.pixels.contains { $0.color == .init(hex: 0xB27D67) })
}

@Test func classicCrewSupportsAllThemesAccessoriesAndPrivateCustomizationStore() throws {
    for character in ClassicCrewSprites.CharacterID.allCases {
        let baseline = ClassicCrewSprites.sprite(for: character)
        for theme in CharacterColorTheme.allCases where theme != .classic {
            let themed = ClassicCrewSprites.sprite(
                for: character,
                customization: CharacterCustomization(theme: theme, accessory: .none)
            )
            #expect(themed.width == 32 && themed.height == 30)
            #expect(themed.pixels.allSatisfy { $0.x >= 0 && $0.x < 32 && $0.y >= 0 && $0.y < 30 })
            #expect(themed.pixels != baseline.pixels)
        }
        for accessory in CharacterAccessory.allCases where accessory != .none {
            let dressed = ClassicCrewSprites.sprite(
                for: character,
                customization: CharacterCustomization(theme: .classic, accessory: accessory)
            )
            #expect(dressed.width == 32 && dressed.height == 30)
            #expect(dressed.pixels.allSatisfy { $0.x >= 0 && $0.x < 32 && $0.y >= 0 && $0.y < 30 })
            #expect(dressed.pixels != baseline.pixels)
        }
    }

    let longName = "  Nova\nSuperLongCharacterNickname  "
    let sanitized = CharacterCustomization.sanitizeNickname(longName)
    #expect(sanitized == "Nova SuperLongCharac")
    #expect(CharacterCustomization.sanitizeNickname("   \n ") == nil)

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("pp-custom-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = CrewCustomizationStore(directoryURL: tempDir)
    var profile = CrewCustomizationProfile()
    profile.set(CharacterCustomization(theme: .midnight, accessory: .shades, nickname: "Nova"), for: .pip)
    profile.set(CharacterCustomization(theme: .sakura, accessory: .crown, nickname: nil), for: .moss)
    try store.save(profile)

    let loaded = store.load()
    #expect(loaded == profile)
    #expect(loaded.displayName(for: .pip) == "Nova")
    #expect(loaded.displayName(for: .moss) == "Moss")
    #expect(loaded.customization(for: .pip).theme == .midnight)
    #expect(loaded.customization(for: .pip).accessory == .shades)

    let attrs = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)
    let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
    #expect((perms & 0o777) == 0o600)
}


