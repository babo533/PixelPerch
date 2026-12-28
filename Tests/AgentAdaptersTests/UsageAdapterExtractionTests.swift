import AgentAdapters
import Foundation
import SessionCore
import SessionDiscovery
import Testing

@Test func adaptersExtractOnlyAllowlistedUsageFieldsAndDropAllSecretsAndTranscripts() throws {
    let claude = ClaudeCodeAdapter()
    let codex = CodexAdapter()
    let antigravity = AntigravityAdapter()
    let t0 = Date(timeIntervalSince1970: 1_760_800_000)
    let ctx = HookLaunchContext(workingDirectory: "/work/demo", timestamp: t0)

    let secretMarkers = [
        "sk-ant-secret-key-999",
        "Bearer super-secret-jwt",
        "PRIVATE USER PROMPT TEXT",
        "RAW TRANSCRIPT LINE 42",
        "billing-acct-xyz"
    ]

    let claudePayload = """
    {
      "hook_event_name": "Stop",
      "session_id": "s-claude",
      "api_key": "sk-ant-secret-key-999",
      "authorization": "Bearer super-secret-jwt",
      "prompt": "PRIVATE USER PROMPT TEXT",
      "transcript": "RAW TRANSCRIPT LINE 42",
      "account_id": "billing-acct-xyz",
      "usage": {
        "input_tokens": 1200,
        "output_tokens": 350,
        "cache_read_input_tokens": 800,
        "authorization": "Bearer super-secret-jwt"
      },
      "rate_limit_hit": true,
      "rate_limit_wait_seconds": 14.5,
      "quota_percent_remaining": 17.5
    }
    """

    let codexPayload = """
    {
      "event": "agent-turn-complete",
      "session_id": "s-codex",
      "api_key": "sk-ant-secret-key-999",
      "authorization": "Bearer super-secret-jwt",
      "prompt": "PRIVATE USER PROMPT TEXT",
      "transcript": "RAW TRANSCRIPT LINE 42",
      "usage": {
        "inputTokens": 450,
        "outputTokens": 150,
        "cacheReadTokens": 90
      },
      "rateLimitHit": false,
      "quotaPercentRemaining": 62.0
    }
    """

    let agyPayload = """
    {
      "hookEventName": "Stop",
      "conversationId": "s-agy",
      "api_key": "sk-ant-secret-key-999",
      "authorization": "Bearer super-secret-jwt",
      "lastUserInput": "PRIVATE USER PROMPT TEXT",
      "transcript": "RAW TRANSCRIPT LINE 42",
      "input_tokens": 700,
      "output_tokens": 210,
      "rate_limit_hit": true,
      "rate_limit_wait_seconds": 8.0,
      "quota_percent_remaining": 4.5
    }
    """

    let claudeEv = try claude.translate(payload: Data(claudePayload.utf8), context: ctx)
    let codexEv = try codex.translate(payload: Data(codexPayload.utf8), context: ctx)
    let agyEv = try antigravity.translate(payload: Data(agyPayload.utf8), context: ctx)

    #expect(claudeEv.usage?.inputTokens == 1200)
    #expect(claudeEv.usage?.outputTokens == 350)
    #expect(claudeEv.usage?.cacheReadTokens == 800)
    #expect(claudeEv.usage?.rateLimitHit == true)
    #expect(claudeEv.usage?.rateLimitWaitSeconds == 14.5)
    #expect(claudeEv.usage?.quotaPercentRemaining == 17.5)

    #expect(codexEv.usage?.inputTokens == 450)
    #expect(codexEv.usage?.outputTokens == 150)
    #expect(codexEv.usage?.cacheReadTokens == 90)
    #expect(codexEv.usage?.rateLimitHit == false)
    #expect(codexEv.usage?.quotaPercentRemaining == 62.0)

    #expect(agyEv.usage?.inputTokens == 700)
    #expect(agyEv.usage?.outputTokens == 210)
    #expect(agyEv.usage?.rateLimitHit == true)
    #expect(agyEv.usage?.rateLimitWaitSeconds == 8.0)
    #expect(agyEv.usage?.quotaPercentRemaining == 4.5)

    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    for ev in [claudeEv, codexEv, agyEv] {
        let json = String(decoding: try encoder.encode(ev), as: UTF8.self)
        for secret in secretMarkers {
            #expect(!json.contains(secret), "Secret substring '\(secret)' leaked into SessionEvent JSON!")
        }
    }
}

@Test func adaptersIgnoreBooleanOrMalformedUsageNumbersAndReturnNilWhenAbsent() throws {
    let claude = ClaudeCodeAdapter()
    let malformedPayload = """
    {
      "hook_event_name": "Stop",
      "session_id": "s-malformed",
      "usage": {
        "input_tokens": true,
        "output_tokens": -55,
        "cache_read_input_tokens": "999"
      },
      "rate_limit_hit": false,
      "quota_percent_remaining": 140.0
    }
    """
    let ev = try claude.translate(payload: Data(malformedPayload.utf8))
    #expect(ev.usage == nil)
}
