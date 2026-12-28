import Foundation
import SessionCore
import SessionDiscovery
import Testing

// All synthetic tokens are constructed dynamically via concatenation/repetition so no
// contiguous realistic credential literals appear in source code (ADR-005 §3 & §5.2).
private enum SyntheticTokens {
    static func pem(kind: String, bodyChar: String, suffix: String = "") -> String {
        let label = kind.isEmpty ? "PRIVATE KEY\(suffix)" : "\(kind) PRIVATE KEY\(suffix)"
        let head = String(repeating: "-", count: 5) + "BEGIN " + label + String(repeating: "-", count: 5)
        let tail = String(repeating: "-", count: 5) + "END " + label + String(repeating: "-", count: 5)
        return head + "\n" + String(repeating: bodyChar, count: 40) + "\n" + tail
    }

    static func pemTruncated(kind: String, bodyChar: String) -> String {
        let head = String(repeating: "-", count: 5) + "BEGIN " + kind + " PRIVATE KEY" + String(repeating: "-", count: 5)
        return head + "\n" + String(repeating: bodyChar, count: 40)
    }

    static func anthropic(char: String = "A") -> String {
        "sk-" + "ant-" + "api03-" + String(repeating: char, count: 24)
    }

    static func openaiBare(char: String = "A") -> String {
        "sk" + "-" + String(repeating: char, count: 24)
    }

    static func openaiPrefixed(_ sub: String, body: String) -> String {
        "sk" + "-" + sub + "-" + body
    }

    static func githubClassic(_ kind: String) -> String {
        "g" + "h" + kind + "_" + String(repeating: "a1", count: 18)
    }

    static func githubPat() -> String {
        "github" + "_pat_" + String(repeating: "f6_", count: 10)
    }

    static func awsAccessKey() -> String {
        "AK" + "IA" + "0123456789" + "ABCDEF"
    }

    static func slack(_ kind: String) -> String {
        "xo" + "x" + kind + "-" + "111111" + "-222222-" + "AABBCCDD"
    }
}

@Test func secretScrubberRedactsAllADR005TruePositiveVectors() {
    let cases: [(input: String, expected: String, rules: [SecretScrubber.Rule])] = [
        (SyntheticTokens.pem(kind: "RSA", bodyChar: "A"), "[REDACTED:pem_private_key]", [.pemPrivateKey]),
        (SyntheticTokens.pem(kind: "", bodyChar: "B"), "[REDACTED:pem_private_key]", [.pemPrivateKey]),
        (SyntheticTokens.pemTruncated(kind: "OPENSSH", bodyChar: "C"), "[REDACTED:pem_private_key]", [.pemPrivateKey]),
        (SyntheticTokens.pem(kind: "PGP", bodyChar: "D", suffix: " BLOCK"), "[REDACTED:pem_private_key]", [.pemPrivateKey]),
        (SyntheticTokens.anthropic(), "[REDACTED:anthropic_api_key]", [.anthropicAPIKey]),
        (SyntheticTokens.openaiBare(), "[REDACTED:openai_api_key]", [.openaiAPIKey]),
        (SyntheticTokens.openaiPrefixed("proj", body: String(repeating: "A1_b-", count: 5)), "[REDACTED:openai_api_key]", [.openaiAPIKey]),
        (SyntheticTokens.openaiPrefixed("svcacct", body: String(repeating: "B", count: 24)), "[REDACTED:openai_api_key]", [.openaiAPIKey]),
        (SyntheticTokens.openaiPrefixed("admin", body: String(repeating: "C", count: 24)), "[REDACTED:openai_api_key]", [.openaiAPIKey]),
        (SyntheticTokens.githubPat(), "[REDACTED:github_token]", [.githubToken]),
        (SyntheticTokens.awsAccessKey(), "[REDACTED:aws_access_key]", [.awsAccessKey]),
        ("\u{1B}[31m" + SyntheticTokens.openaiBare(char: "Z") + "\u{1B}[0m", "[REDACTED:openai_api_key]", [.openaiAPIKey]),
        ("s" + "k-\u{00}" + String(repeating: "Z", count: 24), "[REDACTED:openai_api_key]", [.openaiAPIKey]),
    ]

    for entry in cases {
        #expect(SecretScrubber.detect(entry.input) == entry.rules)
        let redacted = SecretScrubber.redactSecrets(entry.input)
        #expect(redacted == entry.expected)
        #expect(SecretScrubber.redactSecrets(redacted) == redacted)
    }

    for kind in ["p", "o", "u", "s", "r"] {
        let token = SyntheticTokens.githubClassic(kind)
        #expect(SecretScrubber.detect(token) == [.githubToken])
        let redacted = SecretScrubber.redactSecrets(token)
        #expect(redacted == "[REDACTED:github_token]")
        #expect(SecretScrubber.redactSecrets(redacted) == redacted)
    }

    for kind in ["b", "a", "p", "r", "s"] {
        let token = SyntheticTokens.slack(kind)
        #expect(SecretScrubber.detect(token) == [.slackToken])
        let redacted = SecretScrubber.redactSecrets(token)
        #expect(redacted == "[REDACTED:slack_token]")
        #expect(SecretScrubber.redactSecrets(redacted) == redacted)
    }
}

@Test func secretScrubberRedactsMixedLinePreservingDelimitersAndCanonicalOrder() {
    let ant = SyntheticTokens.anthropic()
    let gh = SyntheticTokens.githubClassic("p")
    let aws = SyntheticTokens.awsAccessKey()
    let line = "ANT=\"\(ant)\" (GH=\(gh)) AWS=\(aws)."

    #expect(SecretScrubber.detect(line) == [.anthropicAPIKey, .githubToken, .awsAccessKey])
    let redacted = SecretScrubber.redactSecrets(line)
    #expect(redacted == "ANT=\"[REDACTED:anthropic_api_key]\" (GH=[REDACTED:github_token]) AWS=[REDACTED:aws_access_key].")
    #expect(SecretScrubber.redactSecrets(redacted) == redacted)
}

@Test func secretScrubberHandlesPEMTruncatedAndSameLineHeaders() {
    let head = String(repeating: "-", count: 5) + "BEGIN PRIVATE KEY" + String(repeating: "-", count: 5)
    let tail = String(repeating: "-", count: 5) + "END PRIVATE KEY" + String(repeating: "-", count: 5)

    let truncatedWithProse = head + "\nProc-Type: 4,ENCRYPTED\n" + String(repeating: "Q", count: 32) + "\n\nNext prose line"
    #expect(SecretScrubber.redactSecrets(truncatedWithProse) == "[REDACTED:pem_private_key]\n\nNext prose line")

    let sameLineThenRealKey = head + head + "\n" + String(repeating: "R", count: 32) + "\n" + tail
    #expect(SecretScrubber.redactSecrets(sameLineThenRealKey) == "[REDACTED:pem_private_key][REDACTED:pem_private_key]")
}

@Test func secretScrubberIgnoresFalsePositiveVectors() {
    let publicHead = String(repeating: "-", count: 5) + "BEGIN PUBLIC KEY" + String(repeating: "-", count: 5)
    let publicTail = String(repeating: "-", count: 5) + "END PUBLIC KEY" + String(repeating: "-", count: 5)
    let falsePositives = [
        "sk" + "-short123",
        "sk" + "-ant-short",
        "gh" + "p_example",
        "github" + "_pat_short",
        "xo" + "xb-example",
        "sk" + "-feature-flag-toggle-v2",
        "task-" + String(repeating: "A", count: 24),
        "my-sk" + "-" + String(repeating: "C", count: 24),
        "my_gh" + "p_" + String(repeating: "A", count: 36),
        "AK" + "IA12345",
        "AK" + "IA" + String(repeating: "0", count: 17),
        "ak" + "ia" + String(repeating: "0", count: 16),
        "xo" + "xc-111111-222222-AABBCCDD",
        publicHead + "\n" + String(repeating: "A", count: 40) + "\n" + publicTail,
        String(repeating: "-", count: 5) + "BEGIN ... PRIVATE KEY" + String(repeating: "-", count: 5),
        "[REDACTED:openai_api_key]",
        String(repeating: "a1b2c3d4", count: 5),
    ]

    for sample in falsePositives {
        #expect(SecretScrubber.detect(sample).isEmpty)
        #expect(SecretScrubber.redactSecrets(sample) == sample)
    }
}

@Test func secretScrubberStripsANSIAndControlCharsInBothModes() {
    #expect(SecretScrubber.stripControlChars("\u{1B}[31merror\u{1B}[0m") == "error")
    #expect(SecretScrubber.stripControlChars("\u{1B}[?25lhi\u{1B}[?25h") == "hi")
    #expect(SecretScrubber.stripControlChars("\u{1B}]0;title\u{07}ok") == "ok")
    #expect(SecretScrubber.stripControlChars("\u{1B}]0;t\u{1B}\\ok") == "ok")

    let controls = "a\u{00}b\u{07}c\u{08}d\u{0B}e\u{0C}f\u{1E}g\u{7F}h"
    #expect(SecretScrubber.stripControlChars(controls, preserveNewlinesAndTabs: true) == "abcdefgh")
    #expect(SecretScrubber.stripControlChars(controls, preserveNewlinesAndTabs: false) == "a b c d e f g h")

    #expect(SecretScrubber.stripControlChars("line1\n\tline2\r\nline3", preserveNewlinesAndTabs: true) == "line1\n\tline2\nline3")
    // C1 control U+0085 stripped while normal UTF-8 (é) is preserved.
    #expect(SecretScrubber.stripControlChars("caf\u{00E9}\u{0085}ok", preserveNewlinesAndTabs: true) == "caféok")
    #expect(SecretScrubber.stripControlChars("a\u{2028}b\u{2029}c", preserveNewlinesAndTabs: false) == "a b c")

    // Single-line scrub still catches NUL-split tokens because redactSecrets runs first.
    let nulSplit = "s" + "k-\u{00}" + String(repeating: "Z", count: 24)
    #expect(SecretScrubber.scrub(nulSplit, preserveNewlinesAndTabs: false) == "[REDACTED:openai_api_key]")
    #expect(SecretScrubber.scrub(nulSplit, preserveNewlinesAndTabs: true) == "[REDACTED:openai_api_key]")

    // Preserving internal spaces when collapseSpaces == false.
    #expect(SecretScrubber.stripControlChars("/Users/My  Project", preserveNewlinesAndTabs: false, collapseSpaces: false) == "/Users/My  Project")
}

@Test func secretScrubberLinearTimeOn100KBAdversarialInputs() {
    let repeatedSK = String(repeating: "s" + "k-", count: 35_000) // ~105 KB
    let pemHead = String(repeating: "-", count: 5) + "BEGIN PRIVATE KEY" + String(repeating: "-", count: 5)
    let repeatedPEM = String(repeating: pemHead, count: 3_800) // ~102.6 KB

    let startSK = ContinuousClock.now
    _ = SecretScrubber.redactSecrets(repeatedSK)
    let skDuration = startSK.duration(to: .now)
    #expect(skDuration < .milliseconds(500))

    let startPEM = ContinuousClock.now
    let pemResult = SecretScrubber.redactSecrets(repeatedPEM)
    let pemDuration = startPEM.duration(to: .now)
    #expect(pemDuration < .milliseconds(500))
    #expect(pemResult.contains("[REDACTED:pem_private_key]"))
}

@Test func handoffBuilderRedactsAllSecretFamiliesAndStripsControlsAcrossJSONAndMarkdown() throws {
    let ant = SyntheticTokens.anthropic()
    let oai = SyntheticTokens.openaiBare()
    let gh = SyntheticTokens.githubClassic("p")
    let aws = SyntheticTokens.awsAccessKey()
    let slk = SyntheticTokens.slack("b")
    let pem = SyntheticTokens.pem(kind: "RSA", bodyChar: "K")

    struct SecretMockGitInspector: GitDiffInspecting {
        let statusLine: String
        let diffLine: String

        func inspect(directory: String) -> (statusShort: [String], diffStat: [String]) {
            ([statusLine], [diffLine])
        }
    }

    let inspector = SecretMockGitInspector(
        statusLine: " M \u{1B}[31msecret.env\u{1B}[0m \(gh)\ninjected-line",
        diffLine: " config.yml | 2 +- \(slk)"
    )

    let cwd = "/tmp/my  dir/\(aws)"
    let collision = CollisionWarning(
        conflictingSessionIds: ["s:\(oai)"],
        conflictingCharacters: ["Moss\u{0007}"],
        checkoutRoot: "/tmp/root/\(aws)",
        branch: "feat/\u{1B}[32m\(gh)\u{1B}[0m",
        recommendation: "git worktree add ../wt/\(slk)"
    )
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    let session = SessionSnapshot(
        id: "sid:\(oai)",
        characterSlot: 0,
        characterId: "pip",
        provider: .claudeCode,
        sessionId: "sid:\(oai)",
        launchId: "l1",
        projectName: "proj/\u{1B}[31m\(ant)\u{1B}[0m",
        workingDirectory: cwd,
        gitBranch: "main/\(gh)",
        terminal: "/dev/ttys001",
        terminalApp: .tmux,
        process: nil,
        connectionState: .connected,
        state: .working,
        animationState: .typing,
        activityLabel: "Working",
        digestSummary: "summary \(pem)",
        pendingRequests: [],
        activeSubagentCount: 0,
        milestones: [SessionMilestone(revision: 1, summary: "done \(slk)", timestamp: t0)],
        revision: 1,
        lastSeenRevision: 1,
        focusAvailable: true,
        collisionWarning: collision,
        customLabel: "label \(oai)",
        lastUpdatedAt: t0
    )

    let brief = HandoffBuilder(gitInspector: inspector).build(from: session, targetProvider: .codex)
    let encodedJSON = String(decoding: try JSONEncoder().encode(brief), as: UTF8.self)
    let rawSecrets = [ant, oai, gh, aws, slk, pem, "\u{1B}[31m", "\u{1B}[32m", "\u{1B}[0m", "\u{0007}"]

    for secret in rawSecrets {
        #expect(!encodedJSON.contains(secret))
        #expect(!brief.markdownBrief.contains(secret))
    }

    #expect(brief.sourceSessionId == "sid:[REDACTED:openai_api_key]")
    #expect(brief.projectName == "proj/[REDACTED:anthropic_api_key]")
    #expect(brief.customLabel == "label [REDACTED:openai_api_key]")
    #expect(brief.workingDirectory == "/tmp/my  dir/[REDACTED:aws_access_key]")
    #expect(brief.suggestedLaunchCommand == "cd '/tmp/my  dir/[REDACTED:aws_access_key]' && codex")
    #expect(brief.gitBranch == "main/[REDACTED:github_token]")
    #expect(brief.digestSummary == "summary [REDACTED:pem_private_key]")
    #expect(brief.recentMilestones == ["done [REDACTED:slack_token]"])
    #expect(brief.gitStatusShort == [" M secret.env [REDACTED:github_token] injected-line"])
    #expect(brief.gitDiffStat == [" config.yml | 2 +- [REDACTED:slack_token]"])
    #expect(brief.collisionWarning?.conflictingSessionIds == ["s:[REDACTED:openai_api_key]"])
    #expect(brief.collisionWarning?.conflictingCharacters == ["Moss"])
    #expect(brief.collisionWarning?.checkoutRoot == "/tmp/root/[REDACTED:aws_access_key]")
    #expect(brief.collisionWarning?.branch == "feat/[REDACTED:github_token]")
    #expect(brief.worktreeIsolationCommand == "git worktree add ../wt/[REDACTED:slack_token]")
    #expect(brief.markdownBrief.contains("[REDACTED:pem_private_key]"))
    #expect(brief.markdownBrief.contains("[REDACTED:anthropic_api_key]"))
    #expect(brief.markdownBrief.contains("[REDACTED:openai_api_key]"))
    #expect(brief.markdownBrief.contains("[REDACTED:github_token]"))
    #expect(brief.markdownBrief.contains("[REDACTED:aws_access_key]"))
    #expect(brief.markdownBrief.contains("[REDACTED:slack_token]"))
}
