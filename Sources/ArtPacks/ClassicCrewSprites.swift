import Foundation

/// Authentic 32x30 pixel-art sprites for the official Pixel Perch crew (Pip, Moss, Fig, Sunny)
/// plus the 176x17 grassy floating island platform.
/// Pure Swift data representation so both the macOS SwiftUI Canvas renderer and cross-platform
/// tests/exporters share the exact same artwork pixel-for-pixel.
public enum ClassicCrewSprites {
    public struct RGBAColor: Equatable, Hashable, Sendable {
        public let r: UInt8
        public let g: UInt8
        public let b: UInt8
        public let a: UInt8

        public init(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) {
            self.r = r
            self.g = g
            self.b = b
            self.a = a
        }

        public init(hex: UInt32, alpha: UInt8 = 255) {
            self.r = UInt8((hex >> 16) & 0xFF)
            self.g = UInt8((hex >> 8) & 0xFF)
            self.b = UInt8(hex & 0xFF)
            self.a = alpha
        }
    }

    public struct Pixel: Equatable, Sendable {
        public let x: Int
        public let y: Int
        public let color: RGBAColor

        public init(x: Int, y: Int, color: RGBAColor) {
            self.x = x
            self.y = y
            self.color = color
        }
    }

    public struct SpriteGrid: Equatable, Sendable {
        public let width: Int
        public let height: Int
        public let pixels: [Pixel]

        public init(width: Int, height: Int, pixels: [Pixel]) {
            self.width = width
            self.height = height
            self.pixels = pixels
        }
    }

    public enum CharacterID: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
        case pip
        case moss
        case fig
        case sunny

        public var displayName: String {
            switch self {
            case .pip: return "Pip"
            case .moss: return "Moss"
            case .fig: return "Fig"
            case .sunny: return "Sunny"
            }
        }

        public var lightAccentHex: UInt32 {
            switch self {
            case .pip: return 0x874016
            case .moss: return 0x903332
            case .fig: return 0x664D99
            case .sunny: return 0x217051
            }
        }

        public var darkAccentHex: UInt32 {
            switch self {
            case .pip: return 0xFFBC85
            case .moss: return 0xFFABA0
            case .fig: return 0xCFB5FF
            case .sunny: return 0x83DDBC
            }
        }

        public static func from(characterId: String) -> CharacterID {
            switch characterId.lowercased() {
            case "pip", "fox": return .pip
            case "moss", "frog": return .moss
            case "fig", "cat", "owl": return .fig
            case "sunny", "robin", "penguin": return .sunny
            default: return .pip
            }
        }
    }

    public static let spriteWidth = 32
    public static let spriteHeight = 30
    public static let islandWidth = 176
    public static let islandHeight = 17

    private static let ink = RGBAColor(hex: 0x30283F)
    private static let cream = RGBAColor(hex: 0xFFF6DC)
    private static let pink = RGBAColor(hex: 0xFF9890)

    /// Builds the exact 32x30 pixel grid for Pip, Moss, Fig, or Sunny.
    /// Optionally shows status overlays (`showAlert`, `showSleep`, `showSparkle`).
    public static func sprite(
        for character: CharacterID,
        showAlert: Bool? = nil,
        showSleep: Bool? = nil,
        showSparkle: Bool? = nil
    ) -> SpriteGrid {
        var buffer: [Int: RGBAColor] = [:]

        func setPixel(_ x: Int, _ y: Int, _ color: RGBAColor) {
            guard x >= 0, x < spriteWidth, y >= 0, y < spriteHeight else { return }
            buffer[y * spriteWidth + x] = color
        }

        func fillRect(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ color: RGBAColor) {
            for dy in 0..<h {
                for dx in 0..<w {
                    setPixel(x + dx, y + dy, color)
                }
            }
        }

        func stamp(_ ox: Int, _ oy: Int, _ rows: [String], _ palette: [Character: RGBAColor]) {
            var colors: [Character: RGBAColor] = ["k": ink, "w": cream, "p": pink]
            for (k, v) in palette { colors[k] = v }
            for (j, row) in rows.enumerated() {
                for (i, ch) in row.enumerated() {
                    if let color = colors[ch] {
                        setPixel(ox + i, oy + j, color)
                    }
                }
            }
        }

        switch character {
        case .pip:
            // Pip: Orange fox working on a pixel laptop
            let fur: [Character: RGBAColor] = [
                "a": RGBAColor(hex: 0xFD8B44),
                "b": RGBAColor(hex: 0xC85237),
                "h": RGBAColor(hex: 0xFFC268),
                "s": RGBAColor(hex: 0xE4C8AE)
            ]
            stamp(0, 14, [
                "..kkk", "..kwwkk", ".kwwwwwk", ".kwwswwk", "kwwsssaak",
                "kwaasaaak", "khaaaaabk", "khaaaaabkk", ".kaaaaabbk",
                ".kbaaaabbbkk", "..kkbaaaabbkk", "....kkbbbbbbk", "......kkkkkkk"
            ], fur)
            stamp(6, 5, [
                ".kkk............kkk.", ".khakk........kkahk.", ".khpakkkkkkkkkkapak.",
                ".khppaahhhhhhaappak.", ".khpbaaaaaaaaaabpak.", ".kaaaaaaaaaaaaaaaak.",
                "khaaaaaaaaaaaaaaaaak", "khaaabaaaaaaaaabaaak", "kaaaakkaaaaaaaakkaak",
                "kwaaakkawwwwaaakkawk", "kwwppwwwkkkkwwwppwwk", ".kwwwwwwwkkwwwwwwwk.",
                "..kkwwwwwwwwwwwwkk..", "....kksssssssskk....", "....kbaawwwwaabk....",
                "...khaawwwwwwaabk...", "...kaawwwwwwwwaak...", "...kbbaawwwwaabbk...",
                "....kkbbbbbbbbkk....", "......kkkkkkkk......"
            ], fur)
            stamp(10, 21, [
                "..kkkkkkkkkkkkkkk", "..kllllllllllllmk", "..klmmmmmmmmmmmdk",
                "..klmmmmwwmmmmmdk", "..klmmmwwwwmmmmdk", "..klmmmmwwmmmmmdk",
                "..kmmmmmmmmmmmmdk", "kkkddddddddddddkkk", "kllllllllllllllllk"
            ], [
                "l": RGBAColor(hex: 0xD5DFEF),
                "m": RGBAColor(hex: 0x939FC3),
                "d": RGBAColor(hex: 0x64668C)
            ])
            fillRect(10, 29, 18, 1, ink)

        case .moss:
            // Moss: Green frog with alert exclamation mark
            let green: [Character: RGBAColor] = [
                "g": RGBAColor(hex: 0x80CE63),
                "h": RGBAColor(hex: 0xBCF58E),
                "s": RGBAColor(hex: 0x46A361),
                "u": RGBAColor(hex: 0xF6F5B6)
            ]
            stamp(4, 9, [
                "...kkkkk......kkkkk...", "..khhhhhk....khhhhhk..", ".khggggggkkkkgggggghk.",
                ".kgwwwggghhhhggwwwggk.", ".kgwkkwgggggggwkkwggk.", ".kgwkkwgggggggwkkwggk.",
                "khggwwgggggggggwwggggk", "khgggggggggggggggggggk", "kgpppggkggggggkgggpppk",
                "kgggggggkkkkkkggggggsk", ".ksggggggggggggggggsk.", "..kkssggggggggggsskk..",
                "...kggguuuuuuuugggk...", "..khgguuuuuuuuuugggk..", ".khggguuuuuuuuuuggsgk.",
                "kggskgguuuuuuuuggksggk", "kgsskgssuuuuuussgkssgk", ".kkkksggssssssggskkkk.",
                ".kggggskkkkkksgggggk..", "kghgghgk....kghgghggk.", "kkkkkkkk....kkkkkkkkk."
            ], green)
            stamp(23, 13, [
                "....kk.k", "...khgkkk", "...kggggk", "...kgggsk",
                "..kgsssk.", ".kgggsk..", "kgggsk...", "kgssk....", ".kkk....."
            ], green)
            if showAlert ?? true {
                stamp(13, 0, [
                    ".kkkkk.", "krrrrrk", "krrwrrk", "krrwrrk",
                    "krrrrrk", "krrwrrk", ".kkrrk.", "..krk..", "..kk..."
                ], ["r": RGBAColor(hex: 0xFA6C58)])
            }

        case .fig:
            // Fig: Lilac cat napping with zZ
            let lilac: [Character: RGBAColor] = [
                "a": RGBAColor(hex: 0xB8A0EB),
                "b": RGBAColor(hex: 0x8873BB),
                "h": RGBAColor(hex: 0xDFCCFF),
                "s": RGBAColor(hex: 0x625285)
            ]
            stamp(9, 15, [
                "......kkkkkkkk...kkk", "....kkhhhaaaaakk.khk", "..kkhaaaaaaaaaakkkak",
                ".khaaaaaaaaaaaaaaabk", "khaaaaaaaaaaaababbbk", "kaaaaaaaaaaaababbbk.",
                "kaaaaaaaaaaaakkkk...", "kbaaaaaaaaaaaabbbk..", "kbaaaaaaaaaaaaabbk..",
                "kbbbaaaaaaabbbabbk..", ".kbbbbbbbbbbbbbbk...", "..kkkkkkkkkkkkkk...."
            ], lilac)
            stamp(1, 13, [
                ".kk............kk.", ".khkk........kkhk.", ".khppkkkkkkkkppak.",
                ".khpaaahhhaaappak.", ".khaaaabababaaaak.", "khaaaaabababaaaaak",
                "khaaaaaaaaaaaaaaak", "kaaaaaaaaaaaaaaaak", "kaaakkkaaaakkkaaak",
                "kappaaawkkwaaappak", ".kawwwwwwwwwwwwak.", "..kkwwwwwwwwwwkk..",
                "...kkkkkkkkkkkk..."
            ], lilac)
            stamp(3, 24, [
                "..kkkk...kkkk.....kkkkkk..", ".khhhak.kahhhkkkkkhaaaaak.",
                "khhaaakkkahhaaahhaaaabbak.", "kaaabbbaaabbaaaaaabbbbbbk.",
                ".kkkkkkkkkkkkkkkkkkkkkkk.."
            ], lilac)
            if showSleep ?? true {
                let zColor = RGBAColor(hex: 0x8170BA)
                stamp(17, 8, ["kkkkk", "...k.", "..k..", ".k...", "kkkkk"], ["k": zColor])
                stamp(23, 2, ["kkkkkk", "....k.", "...k..", "..k...", ".k....", "kkkkkk"], ["k": zColor])
            }

        case .sunny:
            // Sunny: Golden chick in teal overalls with celebratory sparkle
            let gold: [Character: RGBAColor] = [
                "a": RGBAColor(hex: 0xFFCE4F),
                "b": RGBAColor(hex: 0xE59232),
                "h": RGBAColor(hex: 0xFFF199),
                "r": RGBAColor(hex: 0xFC8743),
                "g": RGBAColor(hex: 0x48AA98),
                "s": RGBAColor(hex: 0x247D79)
            ]
            stamp(4, 6, [
                "........kk.kk........", ".......khakkak.......", "......kkhaaaakk......",
                "....kkhhhhahhaakk....", "...khaaaaaaaaaaaak...", "..khaaaaaaaaaaaaaak..",
                "..khaaaaaaaaaaaaaak..", "..kaaaaaaaaaaaaaaak..", "..kaakkaaaaaaakkaak..",
                "..kaakkakkkkkakkak...", "..kappakrrrrrkappk...", "..kaaaakkkkkkkaabk...",
                "...kbaaaaaaaaaabk....", "....kkggggggggkk...kk", "...kggsssssssggk..khk",
                "..kaksggggggskhakkhak", ".khagwwwwwwwwgaaaaabk", "khaagwwwwwwwwgaabbkk.",
                "kbaagwwwwwwwwgaabk...", ".kkkgbwwwwwwbgkkk....", "....kkggggggkk.......",
                "....krrrkkrrrk.......", "...krrrrkkrrrrk......", "...kkkkkkkkkkkk......"
            ], gold)
            if showSparkle ?? true {
                stamp(23, 1, [
                    "...kk...", "..kwwk..", "..kwwk..", "kkwwwwkk",
                    "kwwwwwwk", "kkwwwwkk", "..kwwk..", "...kk..."
                ], ["k": RGBAColor(hex: 0xB87825), "w": RGBAColor(hex: 0xFFE777)])
            }
        }

        // Overlay status badges if explicitly requested for a different character (e.g. Pip needing approval!)
        if showAlert == true && character != .moss {
            stamp(24, 0, [
                ".kkkkk.", "krrrrrk", "krrwrrk", "krrwrrk",
                "krrrrrk", "krrwrrk", ".kkrrk.", "..krk..", "..kk..."
            ], ["r": RGBAColor(hex: 0xFA6C58)])
        }
        if showSparkle == true && character != .sunny {
            stamp(23, 0, [
                "...kk...", "..kwwk..", "..kwwk..", "kkwwwwkk",
                "kwwwwwwk", "kkwwwwkk", "..kwwk..", "...kk..."
            ], ["k": RGBAColor(hex: 0xB87825), "w": RGBAColor(hex: 0xFFE777)])
        }

        let ordered = buffer.keys.sorted().map { key in
            Pixel(x: key % spriteWidth, y: key / spriteWidth, color: buffer[key]!)
        }
        return SpriteGrid(width: spriteWidth, height: spriteHeight, pixels: ordered)
    }

    /// Generates the exact 176x17 grassy floating island pixel platform.
    public static func grassyIsland() -> SpriteGrid {
        var buffer: [Int: RGBAColor] = [:]

        func setPixel(_ x: Int, _ y: Int, _ color: RGBAColor) {
            guard x >= 0, x < islandWidth, y >= 0, y < islandHeight else { return }
            buffer[y * islandWidth + x] = color
        }

        func fillRect(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ color: RGBAColor) {
            for dy in 0..<h {
                for dx in 0..<w {
                    setPixel(x + dx, y + dy, color)
                }
            }
        }

        let edges = [2, 0, 0, 0, 0, 0, 1, 2, 3, 5, 6, 7, 9, 13, 17, 23, 29]
        for (y, edge) in edges.enumerated() {
            fillRect(edge, y, islandWidth - edge * 2, 1, ink)
        }

        let cTop = RGBAColor(hex: 0xC0EA80)
        let cGrassLight = RGBAColor(hex: 0xA9DA6C)
        let cGrassMid = RGBAColor(hex: 0x85C86A)
        let cGrassDeep = RGBAColor(hex: 0x57A35C)
        let cGrassEdge = RGBAColor(hex: 0x3F684E)
        let cDirtDark = RGBAColor(hex: 0x594052)
        let cDirtSpot = RGBAColor(hex: 0x9B6254)
        let cDirtBase = RGBAColor(hex: 0x785061)

        for x in 1..<(islandWidth - 1) {
            let minEdge = min(x, islandWidth - 1 - x)
            let bottom = edges.lastIndex(where: { $0 < minEdge }) ?? 0
            let grass = 4 + ((x * 37) % 11 < 3 ? 1 : 0) + Int((sin(Double(x) * 0.46) + 1.0).rounded())
            let startY = (x < 3 || x > 172) ? 2 : 1
            if startY < bottom {
                for y in startY..<bottom {
                    let n = (x * 79 + y * 43 + x * y * 3) % 59
                    var color: RGBAColor
                    if y == 1 {
                        color = cTop
                    } else if y < 4 {
                        color = cGrassMid
                    } else if y < grass {
                        color = cGrassDeep
                    } else if y == grass {
                        color = cGrassEdge
                    } else if y >= bottom - 2 {
                        color = cDirtDark
                    } else if n < 5 {
                        color = cDirtSpot
                    } else {
                        color = cDirtBase
                    }
                    if y == 2 && n < 12 {
                        color = cGrassLight
                    }
                    setPixel(x, y, color)
                }
            }
        }

        let pebbleLight = RGBAColor(hex: 0xB27D67)
        let pebbleShadow = RGBAColor(hex: 0x604053)
        for x in [12, 33, 51, 73, 110, 127, 153] {
            fillRect(x, 9, 3, 1, pebbleLight)
            fillRect(x + 1, 10, 3, 1, pebbleShadow)
        }

        let ordered = buffer.keys.sorted().map { key in
            Pixel(x: key % islandWidth, y: key / islandWidth, color: buffer[key]!)
        }
        return SpriteGrid(width: islandWidth, height: islandHeight, pixels: ordered)
    }
}
