import Foundation
import SessionCore
import SessionDiscovery

/// Translates Claude Code hook JSON payloads into privacy-safe `SessionEvent` values.
/// Unknown optional fields are ignored; prompts, raw commands, tool output, and transcripts are never stored.
public struct ClaudeCodeAdapter: AgentAdapter {
    public let provider: SessionCandidate.Agent = .claudeCode

    public init() {}

    public func translate(payload: Data, context: HookLaunchContext = HookLaunchContext()) throws -> SessionEvent {
        let dict = try SafeJSONObject.parse(payload)
        guard let rawEvent = SafeJSONObject.stringValue(in: dict, keys: ["hook_event_name", "event", "type"]) else {
            throw AdapterError.missingEventName
        }

        let sessionId = SafeJSONObject.stringValue(in: dict, keys: ["session_id", "sessionId"]) ?? "claude-session"
        let launchId = SafeJSONObject.stringValue(in: dict, keys: ["launch_id", "launchId"])
            ?? deriveLaunchId(sessionId: sessionId, context: context)
        let cwd = SafeJSONObject.stringValue(in: dict, keys: ["cwd", "working_directory"]) ?? context.workingDirectory
        let eventId = SafeJSONObject.stringValue(in: dict, keys: ["event_id", "eventId"])
        let turnId = SafeJSONObject.stringValue(in: dict, keys: ["turn_id", "turnId"])
        let toolId = SafeJSONObject.stringValue(in: dict, keys: ["tool_use_id", "tool_id", "toolId"])
        let toolName = SafeJSONObject.stringValue(in: dict, keys: ["tool_name", "toolName"])
        let subagentId = SafeJSONObject.stringValue(in: dict, keys: ["subagent_id", "agent_id"])

        // Ephemerally inspect tool_input.command ONLY to classify test/build category; never store raw command!
        let toolInput = dict["tool_input"] as? [String: Any]
        let rawCommand = toolInput?["command"] as? String
        let commandCategory = PrivacySafeClassifier.extractSafeCommandCategory(fromRawCommand: rawCommand)
            ?? SafeJSONObject.stringValue(in: dict, keys: ["command_category"])

        let usage = SafeJSONObject.extractUsageMetrics(from: dict)

        let normalizedEvent = rawEvent.lowercased()
        switch normalizedEvent {
        case "sessionstart", "session_start":
            let isResume = SafeJSONObject.stringValue(in: dict, keys: ["source", "reason"])?.lowercased() == "resume"
            return makeEvent(
                kind: isResume ? .sessionResume : .sessionStart,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                usage: usage, context: context
            )

        case "pretooluse", "pre_tool_use":
            let hint = PrivacySafeClassifier.activityHint(toolName: toolName, commandCategoryHint: commandCategory)
            let editedCount = isEditTool(toolName) ? 1 : nil
            return makeEvent(
                kind: .toolStarted,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                activityHint: hint, editedFileCount: editedCount, usage: usage, context: context
            )

        case "posttooluse", "post_tool_use", "posttoolusefailure", "post_tool_use_failure":
            let exitCode: Int?
            if normalizedEvent.contains("failure") {
                exitCode = SafeJSONObject.intValue(in: dict, keys: ["exit_code", "exitCode"]) ?? 1
            } else if let response = dict["tool_response"] as? [String: Any],
                      let code = SafeJSONObject.intValue(in: response, keys: ["exit_code", "exitCode"]) {
                exitCode = code
            } else {
                exitCode = SafeJSONObject.intValue(in: dict, keys: ["exit_code", "exitCode"])
            }
            let cancelled = SafeJSONObject.boolValue(in: dict, keys: ["cancelled", "interrupted"])
            let outcome = PrivacySafeClassifier.verifiedOutcome(
                toolName: toolName,
                commandCategoryHint: commandCategory,
                exitCode: exitCode,
                cancelled: cancelled
            )
            let editedCount = isEditTool(toolName) ? 1 : nil
            return makeEvent(
                kind: .toolFinished,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                verifiedOutcome: outcome, editedFileCount: editedCount, usage: usage, context: context
            )

        case "permissionrequest", "permission_request":
            let requestId = SafeJSONObject.stringValue(in: dict, keys: ["request_id", "requestId", "tool_use_id"])
            let unmatched = (requestId == nil)
            let label = permissionLabel(toolName: toolName, unmatched: unmatched)
            return makeEvent(
                kind: .approvalRequested,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                requestId: requestId, requestLabel: label, requestUnmatched: unmatched,
                usage: usage, context: context
            )

        case "notification":
            let notifType = SafeJSONObject.stringValue(in: dict, keys: ["notification_type", "subtype"])?.lowercased()
            if notifType == "permission_prompt" || notifType == "elicitation_dialog" {
                let requestId = SafeJSONObject.stringValue(in: dict, keys: ["request_id", "requestId"])
                let unmatched = (requestId == nil)
                return makeEvent(
                    kind: .approvalRequested,
                    eventId: eventId, sessionId: sessionId, launchId: launchId,
                    cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                    requestId: requestId,
                    requestLabel: unmatched ? "Needs checking" : "Awaiting approval",
                    requestUnmatched: unmatched,
                    usage: usage, context: context
                )
            }
            if notifType == "idle_prompt" {
                return makeEvent(
                    kind: .turnCompleted,
                    eventId: eventId, sessionId: sessionId, launchId: launchId,
                    cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                    usage: usage, context: context
                )
            }
            return makeEvent(
                kind: .activity,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                activityHint: .thinking, usage: usage, context: context
            )

        case "approvalresolved", "approval_resolved", "permission_resolved":
            let requestId = SafeJSONObject.stringValue(in: dict, keys: ["request_id", "requestId", "tool_use_id"])
            return makeEvent(
                kind: .approvalResolved,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                requestId: requestId, usage: usage, context: context
            )

        case "stop", "turn_completed":
            return makeEvent(
                kind: .turnCompleted,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                usage: usage, context: context
            )

        case "subagentstart", "subagent_start":
            return makeEvent(
                kind: .subagentStarted,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                usage: usage, context: context
            )

        case "subagentstop", "subagent_stop":
            return makeEvent(
                kind: .subagentFinished,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                usage: usage, context: context
            )

        case "precompact", "pre_compact":
            return makeEvent(
                kind: .contextCompacted,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                usage: usage, context: context
            )

        case "sessionend", "session_end":
            return makeEvent(
                kind: .sessionEnded,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                usage: usage, context: context
            )

        default:
            return makeEvent(
                kind: .activity,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                activityHint: .thinking, usage: usage, context: context
            )
        }
    }

    private func deriveLaunchId(sessionId: String, context: HookLaunchContext) -> String {
        if let proc = context.process {
            return "claude:\(proc.pid):\(proc.startSeconds):\(proc.startMicroseconds)"
        }
        return "claude:\(sessionId)"
    }

    private func isEditTool(_ toolName: String?) -> Bool {
        guard let lower = toolName?.lowercased() else { return false }
        return ["edit", "write", "multiedit", "notebookedit"].contains(lower)
    }

    private func permissionLabel(toolName: String?, unmatched: Bool) -> String {
        if unmatched { return "Needs checking" }
        guard let toolName, !toolName.isEmpty else { return "Awaiting approval" }
        let lower = toolName.lowercased()
        if ["bash", "shell"].contains(lower) { return "Awaiting command approval" }
        if ["edit", "write", "multiedit"].contains(lower) { return "Awaiting edit approval" }
        return "Awaiting approval"
    }

    private func makeEvent(
        kind: SessionEventKind,
        eventId: String?,
        sessionId: String,
        launchId: String,
        cwd: String?,
        turnId: String?,
        toolId: String?,
        subagentId: String?,
        activityHint: ActivityHint? = nil,
        requestId: String? = nil,
        requestLabel: String? = nil,
        requestUnmatched: Bool = false,
        verifiedOutcome: VerifiedOutcome? = nil,
        editedFileCount: Int? = nil,
        usage: SessionUsageMetrics? = nil,
        context: HookLaunchContext
    ) -> SessionEvent {
        SessionEvent(
            eventId: eventId,
            provider: .claudeCode,
            sessionId: sessionId,
            launchId: launchId,
            kind: kind,
            timestamp: context.timestamp,
            process: context.process,
            terminal: context.terminal,
            terminalApp: context.terminalApp,
            workingDirectory: cwd,
            turnId: turnId,
            toolId: toolId,
            subagentId: subagentId,
            activityHint: activityHint,
            requestId: requestId,
            requestLabel: requestLabel,
            requestUnmatched: requestUnmatched,
            verifiedOutcome: verifiedOutcome,
            editedFileCount: editedFileCount,
            usage: usage
        )
    }
}
