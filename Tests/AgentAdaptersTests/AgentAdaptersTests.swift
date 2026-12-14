import AgentAdapters
import Foundation
import SessionCore
import SessionDiscovery
import Testing

@Test func claudeCodexAndAntigravityProduceEquivalentSessionStates() async throws {
    let claude = ClaudeCodeAdapter()
    let codex = CodexAdapter()
    let antigravity = AntigravityAdapter()
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    let ctx = HookLaunchContext(terminal: "/dev/ttys001", terminalApp: .appleTerminal, timestamp: t0)

    let claudePayloads = [
        #"{"hook_event_name":"SessionStart","session_id":"s1","cwd":"/Users/dev/work/app","prompt":"SECRET PROMPT MUST NEVER BE STORED"}"#,
        #"{"hook_event_name":"PreToolUse","session_id":"s1","tool_use_id":"t1","tool_name":"Bash","tool_input":{"command":"swift test --secret-token=hunter2"}}"#,
        #"{"hook_event_name":"PostToolUse","session_id":"s1","tool_use_id":"t1","tool_name":"Bash","tool_input":{"command":"swift test --secret-token=hunter2"},"tool_response":{"exit_code":0,"stdout":"SENSITIVE OUTPUT"}}"#,
        #"{"hook_event_name":"Stop","session_id":"s1"}"#
    ]

    let codexPayloads = [
        #"{"event":"session-start","session_id":"s1","cwd":"/Users/dev/work/app","prompt":"SECRET PROMPT"}"#,
        #"{"event":"pre-tool-use","session_id":"s1","call_id":"t1","tool_name":"shell","command":"swift test --secret-token=hunter2"}"#,
        #"{"event":"post-tool-use","session_id":"s1","call_id":"t1","tool_name":"shell","command":"swift test --secret-token=hunter2","exit_code":0}"#,
        #"{"event":"agent-turn-complete","session_id":"s1"}"#
    ]

    let antigravityPayloads = [
        #"{"hookEventName":"SessionStart","conversationId":"s1","cwd":"/Users/dev/work/app","lastUserInput":"SECRET USER PROMPT","transcriptPath":"/tmp/antigravity-ide/transcript.jsonl"}"#,
        #"{"hookEventName":"PreToolUse","conversationId":"s1","cwd":"/Users/dev/work/app","toolCall":{"id":"t1","name":"run_command","args":{"CommandLine":"swift test --secret-token=hunter2"}}}"#,
        #"{"hookEventName":"PostToolUse","conversationId":"s1","cwd":"/Users/dev/work/app","toolCall":{"id":"t1","name":"run_command","args":{"CommandLine":"swift test --secret-token=hunter2"}}}"#,
        #"{"hookEventName":"Stop","conversationId":"s1","cwd":"/Users/dev/work/app","terminationReason":"NO_TOOL_CALL"}"#
    ]

    func replay(_ adapter: any AgentAdapter, payloads: [String]) async throws -> (SessionSnapshot, String) {
        let store = SessionStore()
        var serializedEvents = ""
        let encoder = JSONEncoder()
        for (idx, p) in payloads.enumerated() {
            let ev = try adapter.translate(
                payload: Data(p.utf8),
                context: HookLaunchContext(terminal: ctx.terminal, terminalApp: ctx.terminalApp, timestamp: t0.addingTimeInterval(Double(idx)))
            )
            serializedEvents += String(decoding: try encoder.encode(ev), as: UTF8.self)
            await store.apply(ev)
        }
        let snap = try #require(await store.snapshot().sessions.first)
        return (snap, serializedEvents)
    }

    let (claudeSnap, claudeRaw) = try await replay(claude, payloads: claudePayloads)
    let (codexSnap, codexRaw) = try await replay(codex, payloads: codexPayloads)
    let (agySnap, agyRaw) = try await replay(antigravity, payloads: antigravityPayloads)

    // Parity across all three providers!
    #expect(claudeSnap.state == .readyForReview)
    #expect(codexSnap.state == .readyForReview)
    #expect(agySnap.state == .readyForReview)
    #expect(claudeSnap.activityLabel == "Tests passed")
    #expect(codexSnap.activityLabel == "Tests passed")
    #expect(agySnap.activityLabel == "Tests passed")

    // Privacy guarantee: secrets, prompts, raw commands, and transcripts NEVER appear in stored events!
    for raw in [claudeRaw, codexRaw, agyRaw] {
        #expect(!raw.contains("hunter2"))
        #expect(!raw.contains("SECRET"))
        #expect(!raw.contains("SENSITIVE OUTPUT"))
        #expect(!raw.contains("transcript.jsonl"))
    }
}

@Test func rejectsUnsupportedMajorVersionAndAllowsUnknownFields() throws {
    let adapter = ClaudeCodeAdapter()
    let futurePayload = #"{"schema_version":2,"hook_event_name":"SessionStart","session_id":"s1"}"#
    #expect(throws: AdapterError.unsupportedMajorVersion(2)) {
        _ = try adapter.translate(payload: Data(futurePayload.utf8))
    }

    let extraFieldsPayload = #"{"schema_version":1,"hook_event_name":"SessionStart","session_id":"s1","future_optional_field":{"nested":true}}"#
    let event = try adapter.translate(payload: Data(extraFieldsPayload.utf8))
    #expect(event.kind == .sessionStart)
}

@Test func hookConfigManagerConnectReconnectDisconnectPreservesUnrelatedHooksCommentsAndPermissions() throws {
    let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("perch-cfg-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }

    let claudeDir = tempHome.appendingPathComponent(".claude", isDirectory: true)
    let codexDir = tempHome.appendingPathComponent(".codex", isDirectory: true)
    let agyDir = tempHome.appendingPathComponent(".gemini/config", isDirectory: true)
    try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: agyDir, withIntermediateDirectories: true)

    // Seed existing Claude settings with unrelated hook + custom preference + 0640 permissions
    let claudeURL = claudeDir.appendingPathComponent("settings.json")
    let initialClaude = """
    {
      "theme": "dark",
      "hooks": {
        "PreToolUse": [
          {
            "matcher": "Bash",
            "hooks": [{ "type": "command", "command": "/usr/local/bin/my-audit-hook" }]
          }
        ]
      }
    }
    """
    try Data(initialClaude.utf8).write(to: claudeURL)
    try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o640))], ofItemAtPath: claudeURL.path)

    // Seed existing Codex config.toml with user comment & table
    let codexURL = codexDir.appendingPathComponent("config.toml")
    let initialCodex = """
    # My personal Codex settings
    model = "gpt-5"

    [features]
    shell_snapshot = true
    """
    try Data(initialCodex.utf8).write(to: codexURL)

    // Seed existing Antigravity hooks.json with unrelated named hook
    let agyURL = agyDir.appendingPathComponent("hooks.json")
    let initialAgy = """
    {
      "my-linter": {
        "Stop": [{ "type": "command", "command": "./lint.sh" }]
      }
    }
    """
    try Data(initialAgy.utf8).write(to: agyURL)

    let manager = HookConfigManager(homeDirectory: tempHome, environment: [:], helperExecutablePath: "/usr/local/bin/perch")

    // Connect + idempotent reconnect for all 3 agents
    for agent in SessionCandidate.Agent.allCases {
        let r1 = try manager.connect(agent)
        #expect(r1.status == .connected)
        let r2 = try manager.connect(agent)
        #expect(r2.status == .connected)
        #expect(r2.installedHookCount == r1.installedHookCount)
    }

    // Verify unrelated content & permissions survived
    let claudeAfter = try String(contentsOf: claudeURL, encoding: .utf8)
    #expect(claudeAfter.contains("/usr/local/bin/my-audit-hook"))
    #expect(claudeAfter.contains("\"theme\" : \"dark\""))
    let claudePerms = (try FileManager.default.attributesOfItem(atPath: claudeURL.path)[.posixPermissions] as? NSNumber)?.intValue
    #expect(claudePerms == 0o640)

    let codexAfter = try String(contentsOf: codexURL, encoding: .utf8)
    #expect(codexAfter.contains("# My personal Codex settings"))
    #expect(codexAfter.contains("shell_snapshot = true"))
    // Verify notify was placed BEFORE `[features]` so it stays in the TOML root table!
    let notifyIdx = try #require(codexAfter.range(of: "notify =")?.lowerBound)
    let tableIdx = try #require(codexAfter.range(of: "[features]")?.lowerBound)
    #expect(notifyIdx < tableIdx)

    let agyAfter = try String(contentsOf: agyURL, encoding: .utf8)
    #expect(agyAfter.contains("my-linter"))
    #expect(agyAfter.contains("pixel-perch"))

    // Surgical disconnect removes ONLY Pixel Perch entries
    for agent in SessionCandidate.Agent.allCases {
        let d = try manager.disconnect(agent)
        #expect(d.status == .notConnected)
    }

    let claudeDisconnected = try String(contentsOf: claudeURL, encoding: .utf8)
    #expect(claudeDisconnected.contains("/usr/local/bin/my-audit-hook"))
    #expect(!claudeDisconnected.contains(HookConfigManager.managedMarker))

    let codexDisconnected = try String(contentsOf: codexURL, encoding: .utf8)
    #expect(codexDisconnected.contains("# My personal Codex settings"))
    #expect(codexDisconnected.contains("shell_snapshot = true"))
    #expect(!codexDisconnected.contains(HookConfigManager.managedMarker))

    let agyDisconnected = try String(contentsOf: agyURL, encoding: .utf8)
    #expect(agyDisconnected.contains("my-linter"))
    #expect(!agyDisconnected.contains("pixel-perch"))
}

@Test func hookConfigManagerRefusesMalformedConfigsWithoutModifyingDisk() throws {
    let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("perch-badcfg-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }

    let claudeDir = tempHome.appendingPathComponent(".claude", isDirectory: true)
    let codexDir = tempHome.appendingPathComponent(".codex", isDirectory: true)
    try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)

    let badJSON = "{ broken json: true "
    let claudeURL = claudeDir.appendingPathComponent("settings.json")
    try Data(badJSON.utf8).write(to: claudeURL)

    let badTOML = "model = \"unterminated string\n"
    let codexURL = codexDir.appendingPathComponent("config.toml")
    try Data(badTOML.utf8).write(to: codexURL)

    let manager = HookConfigManager(homeDirectory: tempHome, environment: [:])

    #expect(throws: HookConfigError.self) {
        _ = try manager.connect(.claudeCode)
    }
    #expect(try String(contentsOf: claudeURL, encoding: .utf8) == badJSON)
    #expect(manager.inspect(.claudeCode).status == .malformedConfig)

    #expect(throws: HookConfigError.self) {
        _ = try manager.connect(.codex)
    }
    #expect(try String(contentsOf: codexURL, encoding: .utf8) == badTOML)
    #expect(manager.inspect(.codex).status == .malformedConfig)
}

@Test func codexConnectRefusesDuplicateRootNotifyAndAcceptsSingleQuotedMultilineTOML() throws {
    let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("perch-toml-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }
    let codexDir = tempHome.appendingPathComponent(".codex", isDirectory: true)
    try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
    let codexURL = codexDir.appendingPathComponent("config.toml")

    // 1. Existing unmanaged `notify` must NOT be duplicated or corrupted!
    let conflicting = """
    # My Codex config
    model = "o3"
    notify = ["osascript", "-e", "beep"]

    [mcp_servers.github]
    command = "gh"
    """
    try Data(conflicting.utf8).write(to: codexURL)
    let manager = HookConfigManager(environment: ["HOME": tempHome.path], helperExecutablePath: "/usr/local/bin/perch")

    do {
        _ = try manager.connect(.codex)
        Issue.record("Expected conflictingSetting error for existing unmanaged notify key")
    } catch let error as HookConfigError {
        if case .conflictingSetting(_, let key, _) = error {
            #expect(key == "notify")
        } else {
            Issue.record("Unexpected HookConfigError: \(error)")
        }
    }
    #expect(try String(contentsOf: codexURL, encoding: .utf8) == conflicting)

    // 2. Valid single-quoted strings and multiline arrays must be accepted cleanly!
    let complexValid = """
    model = 'gpt-5 "beta"'
    args = [
      '--verbose',
      '--color'
    ]
    """
    try Data(complexValid.utf8).write(to: codexURL)
    let report = try manager.connect(.codex)
    #expect(report.status == .connected)
    let after = try String(contentsOf: codexURL, encoding: .utf8)
    #expect(after.contains("model = 'gpt-5 \"beta\"'"))
    #expect(after.contains("'--verbose'"))
}

@Test func codexAdapterHonorsOfficialKebabCaseThreadAndTurnIds() throws {
    let adapter = CodexAdapter()
    let p1 = Data(#"{"type":"agent-turn-complete","thread-id":"codex-thread-42","turn-id":"turn-7","cwd":"/Users/dev/work/web-app"}"#.utf8)
    let p2 = Data(#"{"type":"agent-turn-complete","thread-id":"codex-thread-99","turn-id":"turn-1","cwd":"/Users/dev/work/web-app"}"#.utf8)

    let e1 = try adapter.translate(payload: p1)
    let e2 = try adapter.translate(payload: p2)

    #expect(e1.sessionId == "codex-thread-42")
    #expect(e1.turnId == "turn-7")
    #expect(e2.sessionId == "codex-thread-99")
    #expect(e1.launchId != e2.launchId)
}

@Test func claudeAndCodexPostToolUseTrackEditsWithoutDoubleCounting() async throws {
    let claude = ClaudeCodeAdapter()
    let codex = CodexAdapter()
    let ctx = HookLaunchContext(terminal: "/dev/ttys004", terminalApp: .appleTerminal)

    let preEdit = try claude.translate(payload: Data(#"{"hook_event_name":"PreToolUse","session_id":"s-ed","tool_use_id":"tu-1","tool_name":"Write"}"#.utf8), context: ctx)
    let postEdit = try claude.translate(payload: Data(#"{"hook_event_name":"PostToolUse","session_id":"s-ed","tool_use_id":"tu-1","tool_name":"Write"}"#.utf8), context: ctx)
    let postEditOnly = try claude.translate(payload: Data(#"{"hook_event_name":"PostToolUse","session_id":"s-ed","tool_use_id":"tu-2","tool_name":"MultiEdit"}"#.utf8), context: ctx)
    #expect(postEdit.editedFileCount == 1)
    #expect(postEditOnly.editedFileCount == 1)

    let store = SessionStore()
    await store.apply(preEdit)
    await store.apply(postEdit)
    let afterDedup = try #require(await store.snapshot().sessions.first)
    #expect(afterDedup.hasUnverifiedEdits == true)

    await store.apply(SessionEvent(eventId: "pass-1", provider: .claudeCode, sessionId: "s-ed", launchId: afterDedup.launchId, kind: .toolFinished, verifiedOutcome: .testsPassed))
    await store.apply(postEditOnly)
    let afterPostOnly = try #require(await store.snapshot().sessions.first)
    #expect(afterPostOnly.hasUnverifiedEdits == true)

    let codexPascal = try codex.translate(payload: Data(#"{"hook_event_name":"PostToolUse","session_id":"cx-1","call_id":"call-9","tool_name":"apply_patch"}"#.utf8), context: ctx)
    #expect(codexPascal.kind == .toolFinished)
    #expect(codexPascal.editedFileCount == 1)
}

@Test func hookConfigManagerTogglesAndPreservesVerifyBeforeStopFlag() throws {
    let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("perch-vbs-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }
    try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)

    let manager = HookConfigManager(homeDirectory: tempHome, environment: [:], helperExecutablePath: "/usr/local/bin/perch")

    // Enable verifyBeforeStop on Claude & Antigravity
    let cEnabled = try manager.connect(.claudeCode, verifyBeforeStop: true)
    let aEnabled = try manager.connect(.antigravity, verifyBeforeStop: true)
    #expect(cEnabled.verifyBeforeStopEnabled == true)
    #expect(aEnabled.verifyBeforeStopEnabled == true)

    let claudeText = try String(contentsOf: manager.configPath(for: .claudeCode), encoding: .utf8)
    let agyText = try String(contentsOf: manager.configPath(for: .antigravity), encoding: .utf8)
    #expect(claudeText.contains("--verify-before-stop"))
    #expect(agyText.contains("--verify-before-stop"))

    // Calling connect(agent, verifyBeforeStop: nil) preserves existing choice
    let cPreserved = try manager.connect(.claudeCode)
    let aPreserved = try manager.connect(.antigravity)
    #expect(cPreserved.verifyBeforeStopEnabled == true)
    #expect(aPreserved.verifyBeforeStopEnabled == true)

    // Calling connect(agent, verifyBeforeStop: false) removes it cleanly
    let cDisabled = try manager.connect(.claudeCode, verifyBeforeStop: false)
    let aDisabled = try manager.connect(.antigravity, verifyBeforeStop: false)
    #expect(cDisabled.verifyBeforeStopEnabled == false)
    #expect(aDisabled.verifyBeforeStopEnabled == false)
}

@Test func codexChainExistingNotifyExecutesBothCommandsAndRestoresOriginalOnDisconnect() throws {
    let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("perch-chain-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }
    let codexDir = tempHome.appendingPathComponent(".codex", isDirectory: true)
    let dataDir = tempHome.appendingPathComponent("data", isDirectory: true)
    try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)

    let origLog = tempHome.appendingPathComponent("orig.log")
    let perchLog = tempHome.appendingPathComponent("perch.log")

    let origScript = tempHome.appendingPathComponent("orig-notify.sh")
    try Data("#!/usr/bin/env bash\necho \"ORIG:$1\" >> '\(origLog.path)'\n".utf8).write(to: origScript)
    try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o755))], ofItemAtPath: origScript.path)

    let fakePerch = tempHome.appendingPathComponent("fake-perch.sh")
    try Data("#!/usr/bin/env bash\npayload=$(cat)\necho \"PERCH:$*|STDIN:$payload\" >> '\(perchLog.path)'\n".utf8).write(to: fakePerch)
    try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o755))], ofItemAtPath: fakePerch.path)

    let codexURL = codexDir.appendingPathComponent("config.toml")
    let originalConfig = """
    # User Codex settings
    model = "o3"
    notify = ["\(origScript.path)"]

    [mcp_servers.github]
    command = "gh"
    """
    try Data(originalConfig.utf8).write(to: codexURL)

    let env = ["HOME": tempHome.path, "PIXEL_PERCH_DATA_DIR": dataDir.path]
    let manager = HookConfigManager(homeDirectory: tempHome, environment: env, helperExecutablePath: fakePerch.path)

    // Inspect flags conflict before chaining
    let preInspect = manager.inspect(.codex)
    #expect(preInspect.status == .notConnected)
    #expect(preInspect.hasExistingNotifyConflict == true)

    // Connect with chainExistingNotify: true wraps existing command cleanly
    let chained = try manager.connect(.codex, chainExistingNotify: true)
    #expect(chained.status == .connected)
    #expect(chained.chainedExistingNotify == true)

    // Verify script trailing newline and strict private permissions (0700 script, 0600 backup)
    let wrapperURL = dataDir.appendingPathComponent("codex-notify-chain.sh")
    let backupURL = dataDir.appendingPathComponent("codex-notify-original.json")
    let wrapperContent = try String(contentsOf: wrapperURL, encoding: .utf8)
    #expect(wrapperContent.hasSuffix("\n"))
    let wrapperPerms = (try FileManager.default.attributesOfItem(atPath: wrapperURL.path)[.posixPermissions] as? NSNumber)?.intValue
    let backupPerms = (try FileManager.default.attributesOfItem(atPath: backupURL.path)[.posixPermissions] as? NSNumber)?.intValue
    #expect(wrapperPerms == 0o700)
    #expect(backupPerms == 0o600)

    // Executing the generated wrapper forwards payload to BOTH original command AND fake perch (via stdin)
    let proc = Process()
    proc.executableURL = wrapperURL
    proc.arguments = [#"{"type":"agent-turn-complete","thread-id":"t-chain"}"#]
    try proc.run()
    proc.waitUntilExit()
    #expect(proc.terminationStatus == 0)

    let origOut = try String(contentsOf: origLog, encoding: .utf8)
    let perchOut = try String(contentsOf: perchLog, encoding: .utf8)
    #expect(origOut.contains("ORIG:{\"type\":\"agent-turn-complete\""))
    #expect(perchOut.contains("PERCH:hook --provider codex --marker pixel-perch-hook"))
    #expect(perchOut.contains("STDIN:{\"type\":\"agent-turn-complete\",\"thread-id\":\"t-chain\"}"))

    // Idempotent reconnect preserves the chained wrapper
    let reconnected = try manager.connect(.codex)
    #expect(reconnected.status == .connected)
    #expect(reconnected.chainedExistingNotify == true)

    // Disconnect restores the EXACT original `notify = [...]` line and cleans up wrapper/backup
    let afterDisconnect = try manager.disconnect(.codex)
    #expect(afterDisconnect.status == .notConnected)
    #expect(afterDisconnect.hasExistingNotifyConflict == true)
    let restoredText = try String(contentsOf: codexURL, encoding: .utf8)
    #expect(restoredText.contains("notify = [\"\(origScript.path)\"]"))
    #expect(!restoredText.contains("pixel-perch-hook"))
    #expect(!FileManager.default.fileExists(atPath: wrapperURL.path))
}

@Test func hookConfigManagerPreservesSymlinksClampsPermissionsAndRejectsReadOnlyTargets() throws {
    let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("perch-sym-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }

    let claudeDir = tempHome.appendingPathComponent(".claude", isDirectory: true)
    let dotfilesDir = tempHome.appendingPathComponent("dotfiles", isDirectory: true)
    try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dotfilesDir, withIntermediateDirectories: true)

    // 1. Symlinked settings.json -> dotfiles/claude-settings.json (mode 0600)
    let realTarget = dotfilesDir.appendingPathComponent("claude-settings.json")
    try Data("{\"theme\":\"dark\"}\n".utf8).write(to: realTarget)
    try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: realTarget.path)

    let symlinkURL = claudeDir.appendingPathComponent("settings.json")
    try FileManager.default.createSymbolicLink(atPath: symlinkURL.path, withDestinationPath: "../dotfiles/claude-settings.json")

    let manager = HookConfigManager(homeDirectory: tempHome, environment: [:], helperExecutablePath: "/usr/local/bin/perch")
    let report = try manager.connect(.claudeCode)
    #expect(report.status == .connected)
    #expect(report.expectedHookCount == 11)
    #expect(report.installedHookCount == 11)

    // Symlink itself MUST still be a symlink (never replaced by a regular file)!
    let linkAttrs = try FileManager.default.attributesOfItem(atPath: symlinkURL.path)
    #expect((linkAttrs[.type] as? FileAttributeType) == .typeSymbolicLink)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: symlinkURL.path) == "../dotfiles/claude-settings.json")

    // Target file must preserve 0600 (never symlink's 0777/0755) and contain PostToolUseFailure
    let targetPerms = (try FileManager.default.attributesOfItem(atPath: realTarget.path)[.posixPermissions] as? NSNumber)?.intValue
    #expect(targetPerms == 0o600)
    let targetText = try String(contentsOf: realTarget, encoding: .utf8)
    #expect(targetText.contains("PostToolUseFailure"))
    #expect(targetText.contains("\"theme\" : \"dark\""))

    // 2. Overly permissive 0777 target gets clamped to safe non-executable/non-world-writable 0644
    try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o777))], ofItemAtPath: realTarget.path)
    _ = try manager.connect(.claudeCode)
    let clampedPerms = (try FileManager.default.attributesOfItem(atPath: realTarget.path)[.posixPermissions] as? NSNumber)?.intValue
    #expect(clampedPerms == 0o644)

    // 3. Read-only target (0444, e.g. Nix store) fails cleanly without clobbering the symlink
    try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o444))], ofItemAtPath: realTarget.path)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: realTarget.path)
    }
    do {
        _ = try manager.connect(.claudeCode)
        Issue.record("Expected read-only symlink target to fail cleanly")
    } catch let error as HookConfigError {
        if case let .ioFailed(_, reason) = error {
            #expect(reason.contains("read-only"))
        } else {
            Issue.record("Expected ioFailed error for read-only target, got \(error)")
        }
    }
    let linkAttrsAfterFail = try FileManager.default.attributesOfItem(atPath: symlinkURL.path)
    #expect((linkAttrsAfterFail[.type] as? FileAttributeType) == .typeSymbolicLink)
}

@Test func codexChainSupportsInlineCommentsWithBracketsAndFlagLikePayloads() throws {
    let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("perch-toml-cmt-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }
    let codexDir = tempHome.appendingPathComponent(".codex", isDirectory: true)
    let dataDir = tempHome.appendingPathComponent("data", isDirectory: true)
    try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)

    let perchLog = tempHome.appendingPathComponent("perch-flag.log")
    let fakePerch = tempHome.appendingPathComponent("fake-perch.sh")
    try Data("#!/usr/bin/env bash\nprintf 'ARGS:%s|STDIN:%s\\n' \"$*\" \"$(cat)\" >> '\(perchLog.path)'\n".utf8).write(to: fakePerch)
    try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o755))], ofItemAtPath: fakePerch.path)

    let codexURL = codexDir.appendingPathComponent("config.toml")
    let cfg = """
    model = "o3"
    notify = ["/usr/bin/true", "--ok", "arg#notcomment"] # inline comment with [brackets] and ]
    """
    try Data(cfg.utf8).write(to: codexURL)

    let env = ["HOME": tempHome.path, "PIXEL_PERCH_DATA_DIR": dataDir.path]
    let manager = HookConfigManager(homeDirectory: tempHome, environment: env, helperExecutablePath: fakePerch.path)

    let report = try manager.connect(.codex, chainExistingNotify: true)
    #expect(report.status == .connected)
    #expect(report.chainedExistingNotify == true)

    // Payload starting with '-' is piped via stdin, never passed as a CLI flag to perch!
    let wrapperURL = dataDir.appendingPathComponent("codex-notify-chain.sh")
    let proc = Process()
    proc.executableURL = wrapperURL
    proc.arguments = ["--malicious-flag-looking-payload"]
    try proc.run()
    proc.waitUntilExit()
    #expect(proc.terminationStatus == 0)

    let perchOut = try String(contentsOf: perchLog, encoding: .utf8)
    #expect(perchOut.contains("ARGS:hook --provider codex --marker pixel-perch-hook|STDIN:--malicious-flag-looking-payload"))

    // Disconnect restores the original line including the inline comment verbatim
    _ = try manager.disconnect(.codex)
    let restored = try String(contentsOf: codexURL, encoding: .utf8)
    #expect(restored.contains(#"notify = ["/usr/bin/true", "--ok", "arg#notcomment"] # inline comment with [brackets] and ]"#))
}

@Test func privacySafeClassifierHandlesEnvPrefixesCdChainsAndMultiTokenCommands() {
    #expect(PrivacySafeClassifier.extractSafeCommandCategory(fromRawCommand: "npm run build") == "build")
    #expect(PrivacySafeClassifier.extractSafeCommandCategory(fromRawCommand: "npm run test") == "test")
    #expect(PrivacySafeClassifier.extractSafeCommandCategory(fromRawCommand: "pnpm run test") == "test")
    #expect(PrivacySafeClassifier.extractSafeCommandCategory(fromRawCommand: "pnpm run build") == "build")
    #expect(PrivacySafeClassifier.extractSafeCommandCategory(fromRawCommand: "yarn run build") == "build")
    #expect(PrivacySafeClassifier.extractSafeCommandCategory(fromRawCommand: "yarn run test:unit") == "test")
    #expect(PrivacySafeClassifier.extractSafeCommandCategory(fromRawCommand: "CI=1 swift test") == "test")
    #expect(PrivacySafeClassifier.extractSafeCommandCategory(fromRawCommand: "FOO=bar NODE_ENV=\"test\" pnpm run test --watch=false") == "test")
    #expect(PrivacySafeClassifier.extractSafeCommandCategory(fromRawCommand: "cd api && pytest -q") == "test")
    #expect(PrivacySafeClassifier.extractSafeCommandCategory(fromRawCommand: "cd \"my app\" && env CI=1 cargo build") == "build")
    #expect(PrivacySafeClassifier.extractSafeCommandCategory(fromRawCommand: "export FOO=1 && cd api && python3 -m pytest") == "test")

    // Must not false-positive on unrelated commands mentioning test/build as arguments
    #expect(PrivacySafeClassifier.extractSafeCommandCategory(fromRawCommand: "echo \"swift test\"") == nil)
    #expect(PrivacySafeClassifier.extractSafeCommandCategory(fromRawCommand: "rm -rf build") == nil)
    #expect(PrivacySafeClassifier.extractSafeCommandCategory(fromRawCommand: "git commit -m \"fix test\"") == nil)
}



