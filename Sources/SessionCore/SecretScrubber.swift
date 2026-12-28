import Foundation

/// Pure, Sendable, linear-time secret and control-character scrubber mirroring
/// `team_board.py` (ADR-005). Zero external dependencies, zero backtracking regexes.
/// Uses UTF-8 byte scanning so Swift 6 strict concurrency on Linux and macOS has
/// zero `NSRegularExpression` Sendable issues.
public enum SecretScrubber: Sendable {
    public enum Rule: String, CaseIterable, Sendable, Equatable {
        case pemPrivateKey = "pem_private_key"
        case anthropicAPIKey = "anthropic_api_key"
        case openaiAPIKey = "openai_api_key"
        case githubToken = "github_token"
        case awsAccessKey = "aws_access_key"
        case slackToken = "slack_token"
    }

    private static let pemBeginPrefix = Array("-----BEGIN ".utf8)
    private static let pemEndPrefix = Array("-----END ".utf8)
    private static let pemTailShort = Array("PRIVATE KEY-----".utf8)
    private static let pemTailBlock = Array("PRIVATE KEY BLOCK-----".utf8)
    private static let pemProcType = Array("Proc-Type:".utf8)
    private static let pemDekInfo = Array("DEK-Info:".utf8)

    private static let anthropicPrefix = Array("sk-ant-".utf8)
    private static let openaiPrefix = Array("sk-".utf8)
    private static let openaiSubPrefixes: [[UInt8]] = [
        Array("proj-".utf8),
        Array("svcacct-".utf8),
        Array("admin-".utf8),
    ]
    private static let antSubPrefix = Array("ant-".utf8)
    private static let githubPatPrefix = Array("github_pat_".utf8)
    private static let awsPrefix = Array("AKIA".utf8)

    /// Returns deduplicated matched rule identifiers in canonical order.
    /// Drops ANSI CSI/OSC and non-whitespace controls (`\x00-\x08\x0b\x0c\x0e-\x1f\x7f\x80-\x9f`)
    /// before scanning so colored or NUL-split tokens cannot bypass detection in either mode.
    /// Never includes or logs matched secret substrings.
    public static func detect(_ text: String) -> [Rule] {
        guard !text.isEmpty else { return [] }
        let prepared = stripNonWhitespaceControls(stripANSISequences(Array(text.utf8)))
        var matched = Set<Rule>()
        _ = scanSecrets(prepared, emitOutput: false) { rule in
            matched.insert(rule)
        }
        return Rule.allCases.filter { matched.contains($0) }
    }

    /// Drops ANSI CSI/OSC and non-whitespace controls before scanning, then replaces matched
    /// secret spans with `[REDACTED:<rule.rawValue>]`.
    /// Idempotent: `redactSecrets(redactSecrets(x)) == redactSecrets(x)`.
    public static func redactSecrets(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let prepared = stripNonWhitespaceControls(stripANSISequences(Array(text.utf8)))
        let output = scanSecrets(prepared, emitOutput: true, onMatch: { _ in })
        return String(decoding: output, as: UTF8.self)
    }

    /// Strips ANSI CSI/OSC escape sequences first, then disallowed control chars.
    /// - `preserveNewlinesAndTabs == true`: normalizes CRLF/CR to LF, keeps LF/TAB, drops C0/DEL/C1.
    /// - `preserveNewlinesAndTabs == false`: replaces CR/LF/TAB and controls with space,
    ///   collapses repeated spaces (unless `collapseSpaces == false`), and trims.
    public static func stripControlChars(
        _ text: String,
        preserveNewlinesAndTabs: Bool = true,
        collapseSpaces: Bool = true
    ) -> String {
        guard !text.isEmpty else { return text }
        let noANSI = stripANSISequences(Array(text.utf8))
        let n = noANSI.count
        var out: [UInt8] = []
        out.reserveCapacity(n)

        var i = 0
        if preserveNewlinesAndTabs {
            while i < n {
                let b = noANSI[i]
                if b == 0x0D {
                    out.append(0x0A)
                    if i + 1 < n && noANSI[i + 1] == 0x0A {
                        i += 2
                    } else {
                        i += 1
                    }
                    continue
                }
                if b == 0x0A || b == 0x09 {
                    out.append(b)
                    i += 1
                    continue
                }
                if b == 0xC2 && i + 1 < n && isC1SecondByte(noANSI[i + 1]) {
                    i += 2
                    continue
                }
                if isDisallowedC0OrDel(b) {
                    i += 1
                    continue
                }
                out.append(b)
                i += 1
            }
            return String(decoding: out, as: UTF8.self)
        }

        // Single-line mode: replace CR/LF/TAB, C0/DEL, C1, and U+2028/U+2029 with ASCII space.
        while i < n {
            let b = noANSI[i]
            if b == 0x0D {
                appendSpace(&out, collapseSpaces: collapseSpaces)
                if i + 1 < n && noANSI[i + 1] == 0x0A {
                    i += 2
                } else {
                    i += 1
                }
                continue
            }
            if b == 0x0A || b == 0x09 || isDisallowedC0OrDel(b) {
                appendSpace(&out, collapseSpaces: collapseSpaces)
                i += 1
                continue
            }
            if b == 0xC2 && i + 1 < n && isC1SecondByte(noANSI[i + 1]) {
                appendSpace(&out, collapseSpaces: collapseSpaces)
                i += 2
                continue
            }
            if b == 0xE2 && i + 2 < n && noANSI[i + 1] == 0x80 && (noANSI[i + 2] == 0xA8 || noANSI[i + 2] == 0xA9) {
                appendSpace(&out, collapseSpaces: collapseSpaces)
                i += 3
                continue
            }
            out.append(b)
            i += 1
        }

        var start = 0
        var end = out.count
        while start < end && out[start] == 0x20 { start += 1 }
        while end > start && out[end - 1] == 0x20 { end -= 1 }
        if start == 0 && end == out.count {
            return String(decoding: out, as: UTF8.self)
        }
        return String(decoding: out[start..<end], as: UTF8.self)
    }

    /// Defense-in-depth sanitizer: calls `redactSecrets` (which drops ANSI and non-whitespace
    /// controls before matching, closing NUL-split bypasses even in single-line mode), then
    /// applies `stripControlChars` with the requested line/space mode.
    /// Idempotent: `scrub(scrub(x)) == scrub(x)`.
    public static func scrub(
        _ text: String,
        preserveNewlinesAndTabs: Bool = true,
        collapseSpaces: Bool = true
    ) -> String {
        let redacted = redactSecrets(text)
        return stripControlChars(
            redacted,
            preserveNewlinesAndTabs: preserveNewlinesAndTabs,
            collapseSpaces: collapseSpaces
        )
    }

    // MARK: - ANSI & control stripping

    /// Strips CSI (`ESC [ [0-9;?]* [ -/]* [@-~]`) and OSC (`ESC ] [^\x07\x1b]* (BEL | ESC \)`)
    /// sequences in strict linear time.
    private static func stripANSISequences(_ bytes: [UInt8]) -> [UInt8] {
        let n = bytes.count
        var out: [UInt8] = []
        out.reserveCapacity(n)
        var i = 0
        while i < n {
            let b = bytes[i]
            if b == 0x1B && i + 1 < n {
                let next = bytes[i + 1]
                if next == 0x5B { // '[' -> CSI
                    var j = i + 2
                    while j < n && isCSIParamByte(bytes[j]) { j += 1 }
                    while j < n && bytes[j] >= 0x20 && bytes[j] <= 0x2F { j += 1 }
                    if j < n && bytes[j] >= 0x40 && bytes[j] <= 0x7E {
                        i = j + 1
                        continue
                    }
                } else if next == 0x5D { // ']' -> OSC
                    var j = i + 2
                    while j < n && bytes[j] != 0x07 && bytes[j] != 0x1B { j += 1 }
                    if j < n {
                        if bytes[j] == 0x07 {
                            i = j + 1
                            continue
                        }
                        if bytes[j] == 0x1B && j + 1 < n && bytes[j + 1] == 0x5C {
                            i = j + 2
                            continue
                        }
                    }
                }
            }
            out.append(b)
            i += 1
        }
        return out
    }

    /// Drops `\x00-\x08`, `\x0b`, `\x0c`, `\x0e-\x1f`, `\x7f`, and UTF-8 C1 controls (`0xC2 0x80..0x9F`).
    /// Preserves `\t` (0x09), `\n` (0x0A), and `\r` (0x0D).
    private static func stripNonWhitespaceControls(_ bytes: [UInt8]) -> [UInt8] {
        let n = bytes.count
        var out: [UInt8] = []
        out.reserveCapacity(n)
        var i = 0
        while i < n {
            let b = bytes[i]
            if b == 0xC2 && i + 1 < n && isC1SecondByte(bytes[i + 1]) {
                i += 2
                continue
            }
            if isDisallowedC0OrDel(b) {
                i += 1
                continue
            }
            out.append(b)
            i += 1
        }
        return out
    }

    // MARK: - Linear-time secret scanner

    private static func scanSecrets(
        _ bytes: [UInt8],
        emitOutput: Bool,
        onMatch: (Rule) -> Void
    ) -> [UInt8] {
        let n = bytes.count
        var out: [UInt8] = []
        if emitOutput { out.reserveCapacity(n) }

        var i = 0
        while i < n {
            let b = bytes[i]

            // 1. PEM private keys (no leading token-char boundary required).
            if b == UInt8(ascii: "-"), let headerEnd = matchPEMMarker(bytes, at: i, isEnd: false) {
                let end = findPEMRedactionEnd(bytes, headerEnd: headerEnd)
                onMatch(.pemPrivateKey)
                if emitOutput {
                    out.append(contentsOf: "[REDACTED:\(Rule.pemPrivateKey.rawValue)]".utf8)
                }
                i = end
                continue
            }

            // Rules 2-6 all require a leading non-token boundary `(?<![A-Za-z0-9_-])`.
            let atLeadingBoundary = (i == 0) || !isTokenChar(bytes[i - 1])
            if atLeadingBoundary {
                var matched: (rule: Rule, end: Int)?
                switch b {
                case UInt8(ascii: "s"):
                    // 2. anthropic_api_key MUST precede openai_api_key.
                    if let end = matchAnthropicAPIKey(bytes, at: i) {
                        matched = (.anthropicAPIKey, end)
                    } else if let end = matchOpenAIAPIKey(bytes, at: i) {
                        matched = (.openaiAPIKey, end)
                    }
                case UInt8(ascii: "g"):
                    if let end = matchGitHubToken(bytes, at: i) {
                        matched = (.githubToken, end)
                    }
                case UInt8(ascii: "A"):
                    if let end = matchAWSAccessKey(bytes, at: i) {
                        matched = (.awsAccessKey, end)
                    }
                case UInt8(ascii: "x"):
                    if let end = matchSlackToken(bytes, at: i) {
                        matched = (.slackToken, end)
                    }
                default:
                    break
                }

                if let matched {
                    onMatch(matched.rule)
                    if emitOutput {
                        out.append(contentsOf: "[REDACTED:\(matched.rule.rawValue)]".utf8)
                    }
                    i = matched.end
                    continue
                }
            }

            if emitOutput { out.append(b) }
            i += 1
        }
        return out
    }

    // Rule 1: `-----BEGIN|END (?:[A-Z0-9]{1,16} ){0,4}PRIVATE KEY(?: BLOCK)?-----`
    private static func matchPEMMarker(_ bytes: [UInt8], at start: Int, isEnd: Bool) -> Int? {
        let prefix = isEnd ? pemEndPrefix : pemBeginPrefix
        guard hasPrefix(bytes, at: start, prefix) else { return nil }
        var pos = start + prefix.count
        let n = bytes.count

        for wordIndex in 0...4 {
            if hasPrefix(bytes, at: pos, pemTailBlock) {
                return pos + pemTailBlock.count
            }
            if hasPrefix(bytes, at: pos, pemTailShort) {
                return pos + pemTailShort.count
            }
            if wordIndex == 4 { break }
            var len = 0
            while pos + len < n && len < 16 && isASCIIUpperOrDigit(bytes[pos + len]) {
                len += 1
            }
            guard len >= 1, pos + len < n, bytes[pos + len] == 0x20 else {
                return nil
            }
            pos += len + 1
        }
        return nil
    }

    private static func findPEMRedactionEnd(_ bytes: [UInt8], headerEnd: Int) -> Int {
        let n = bytes.count
        var nextHeaderStart: Int?
        var scan = headerEnd
        while scan < n {
            if bytes[scan] == UInt8(ascii: "-") {
                if let footerEnd = matchPEMMarker(bytes, at: scan, isEnd: true) {
                    return footerEnd
                }
                if matchPEMMarker(bytes, at: scan, isEnd: false) != nil {
                    nextHeaderStart = scan
                    break
                }
            }
            scan += 1
        }

        // Truncated key (no matching footer before next header or EOF): redact through end of
        // the header line (stopping before another header on the same line) plus any immediately
        // following base64 or Proc-Type/DEK-Info lines.
        let lineLimit = nextHeaderStart ?? n
        var pos = headerEnd
        while pos < lineLimit && bytes[pos] != 0x0A && bytes[pos] != 0x0D {
            pos += 1
        }
        var redactedEnd = pos

        while redactedEnd < lineLimit {
            let afterBreak: Int
            if bytes[redactedEnd] == 0x0D {
                afterBreak = (redactedEnd + 1 < n && bytes[redactedEnd + 1] == 0x0A)
                    ? redactedEnd + 2
                    : redactedEnd + 1
            } else if bytes[redactedEnd] == 0x0A {
                afterBreak = redactedEnd + 1
            } else {
                break
            }

            if afterBreak >= lineLimit { break }
            var lineEnd = afterBreak
            while lineEnd < lineLimit && bytes[lineEnd] != 0x0A && bytes[lineEnd] != 0x0D {
                lineEnd += 1
            }
            if isPEMBodyLine(bytes, start: afterBreak, end: lineEnd) {
                redactedEnd = lineEnd
            } else {
                break
            }
        }
        return redactedEnd
    }

    private static func isPEMBodyLine(_ bytes: [UInt8], start: Int, end: Int) -> Bool {
        if start >= end { return false }
        let sliceLen = end - start
        if sliceLen >= pemProcType.count && hasPrefix(bytes, at: start, pemProcType) {
            return true
        }
        if sliceLen >= pemDekInfo.count && hasPrefix(bytes, at: start, pemDekInfo) {
            return true
        }
        var j = start
        while j < end && isBase64Char(bytes[j]) {
            j += 1
        }
        guard j - start >= 16 else { return false }
        while j < end {
            let b = bytes[j]
            if b != 0x20 && b != 0x09 { return false }
            j += 1
        }
        return true
    }

    // Rule 2: `sk-ant-[A-Za-z0-9_-]{20,}`
    private static func matchAnthropicAPIKey(_ bytes: [UInt8], at start: Int) -> Int? {
        guard hasPrefix(bytes, at: start, anthropicPrefix) else { return nil }
        let bodyStart = start + anthropicPrefix.count
        var j = bodyStart
        while j < bytes.count && isTokenChar(bytes[j]) { j += 1 }
        return (j - bodyStart >= 20) ? j : nil
    }

    // Rule 3: `sk-(?:(?:proj|svcacct|admin)-[A-Za-z0-9_-]{20,}|(?!ant-)[A-Za-z0-9]{20,})`
    private static func matchOpenAIAPIKey(_ bytes: [UInt8], at start: Int) -> Int? {
        guard hasPrefix(bytes, at: start, openaiPrefix) else { return nil }
        let bodyStart = start + openaiPrefix.count
        let n = bytes.count

        for sub in openaiSubPrefixes where hasPrefix(bytes, at: bodyStart, sub) {
            let pStart = bodyStart + sub.count
            var j = pStart
            while j < n && isTokenChar(bytes[j]) { j += 1 }
            return (j - pStart >= 20) ? j : nil
        }

        if hasPrefix(bytes, at: bodyStart, antSubPrefix) {
            return nil
        }
        var j = bodyStart
        while j < n && isASCIIAlnum(bytes[j]) { j += 1 }
        guard j - bodyStart >= 20, j == n || !isTokenChar(bytes[j]) else {
            return nil
        }
        return j
    }

    // Rule 4: `(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})`
    private static func matchGitHubToken(_ bytes: [UInt8], at start: Int) -> Int? {
        let n = bytes.count
        if start + 4 <= n,
           bytes[start] == UInt8(ascii: "g"),
           bytes[start + 1] == UInt8(ascii: "h"),
           isGitHubClassicKind(bytes[start + 2]),
           bytes[start + 3] == UInt8(ascii: "_") {
            let bodyStart = start + 4
            var j = bodyStart
            while j < n && isASCIIAlnum(bytes[j]) { j += 1 }
            guard j - bodyStart >= 20, j == n || !isTokenChar(bytes[j]) else {
                return nil
            }
            return j
        }

        if hasPrefix(bytes, at: start, githubPatPrefix) {
            let bodyStart = start + githubPatPrefix.count
            var j = bodyStart
            while j < n && (isASCIIAlnum(bytes[j]) || bytes[j] == UInt8(ascii: "_")) { j += 1 }
            guard j - bodyStart >= 20, j == n || !isTokenChar(bytes[j]) else {
                return nil
            }
            return j
        }
        return nil
    }

    // Rule 5: `AKIA[0-9A-Z]{16}`
    private static func matchAWSAccessKey(_ bytes: [UInt8], at start: Int) -> Int? {
        let end = start + 20
        guard end <= bytes.count, hasPrefix(bytes, at: start, awsPrefix) else { return nil }
        for k in (start + 4)..<end where !isASCIIUpperOrDigit(bytes[k]) {
            return nil
        }
        guard end == bytes.count || !isTokenChar(bytes[end]) else { return nil }
        return end
    }

    // Rule 6: `xox[baprs]-[A-Za-z0-9-]{16,}`
    private static func matchSlackToken(_ bytes: [UInt8], at start: Int) -> Int? {
        let n = bytes.count
        guard start + 5 <= n,
              bytes[start] == UInt8(ascii: "x"),
              bytes[start + 1] == UInt8(ascii: "o"),
              bytes[start + 2] == UInt8(ascii: "x"),
              isSlackKind(bytes[start + 3]),
              bytes[start + 4] == UInt8(ascii: "-") else {
            return nil
        }
        let bodyStart = start + 5
        var j = bodyStart
        while j < n && (isASCIIAlnum(bytes[j]) || bytes[j] == UInt8(ascii: "-")) { j += 1 }
        guard j - bodyStart >= 16, j == n || !isTokenChar(bytes[j]) else {
            return nil
        }
        return j
    }

    // MARK: - Byte predicates

    @inline(__always)
    private static func hasPrefix(_ bytes: [UInt8], at start: Int, _ prefix: [UInt8]) -> Bool {
        let len = prefix.count
        guard start + len <= bytes.count else { return false }
        for offset in 0..<len where bytes[start + offset] != prefix[offset] {
            return false
        }
        return true
    }

    @inline(__always)
    private static func appendSpace(_ out: inout [UInt8], collapseSpaces: Bool) {
        if collapseSpaces && out.last == 0x20 { return }
        out.append(0x20)
    }

    @inline(__always)
    private static func isCSIParamByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || b == 0x3B || b == 0x3F
    }

    @inline(__always)
    private static func isDisallowedC0OrDel(_ b: UInt8) -> Bool {
        b <= 0x08 || b == 0x0B || b == 0x0C || (b >= 0x0E && b <= 0x1F) || b == 0x7F
    }

    @inline(__always)
    private static func isC1SecondByte(_ b: UInt8) -> Bool {
        b >= 0x80 && b <= 0x9F
    }

    @inline(__always)
    private static func isASCIIUpperOrDigit(_ b: UInt8) -> Bool {
        (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z"))
            || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
    }

    @inline(__always)
    private static func isASCIIAlnum(_ b: UInt8) -> Bool {
        isASCIIUpperOrDigit(b) || (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
    }

    @inline(__always)
    private static func isTokenChar(_ b: UInt8) -> Bool {
        isASCIIAlnum(b) || b == UInt8(ascii: "_") || b == UInt8(ascii: "-")
    }

    @inline(__always)
    private static func isBase64Char(_ b: UInt8) -> Bool {
        isASCIIAlnum(b) || b == UInt8(ascii: "+") || b == UInt8(ascii: "/") || b == UInt8(ascii: "=")
    }

    @inline(__always)
    private static func isGitHubClassicKind(_ b: UInt8) -> Bool {
        b == UInt8(ascii: "p")
            || b == UInt8(ascii: "o")
            || b == UInt8(ascii: "u")
            || b == UInt8(ascii: "s")
            || b == UInt8(ascii: "r")
    }

    @inline(__always)
    private static func isSlackKind(_ b: UInt8) -> Bool {
        b == UInt8(ascii: "b")
            || b == UInt8(ascii: "a")
            || b == UInt8(ascii: "p")
            || b == UInt8(ascii: "r")
            || b == UInt8(ascii: "s")
    }
}
