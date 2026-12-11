import Foundation
import SessionDiscovery

do {
    let candidates = try SessionDiscovery().scan()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    print(String(decoding: try encoder.encode(candidates), as: UTF8.self))
} catch {
    FileHandle.standardError.write(Data("perch-discover: \(error.localizedDescription)\n".utf8))
    exit(EXIT_FAILURE)
}
