import Foundation
import SessionCore
import SessionDiscovery

/// Translates Codex CLI hook payloads into the exact same shared `SessionEvent` model as Claude Code,
/// ensuring cross-provider parity in `SessionStore`.
public struct CodexAdapter: AgentAdapter {
    public let provider: SessionCandidate.Agent = .codex

    public init() {}

    public func translate(payload: Data, context: HookLaunchContext = HookLaunchContext()) throws -> SessionEvent {
        let dict = try SafeJSONObject.parse(payload)
        guard let rawEvent = SafeJSONObject.stringValue(in: dict, keys: ["event", "hook_event_name", "type"]) else {
            throw AdapterError.missingEventName
        }

        let sessionId = SafeJSONObject.stringValue(in: dict, keys: ["session_id", "session-id", "thread_id", "thread-id", "sessionId", "threadId"]) ?? "codex-session"
        let launchId = SafeJSONObject.stringValue(in: dict, keys: ["launch_id", "launch-id", "launchId"])
            ?? deriveLaunchId(sessionId: sessionId, context: context)
        let cwd = SafeJSONObject.stringValue(in: dict, keys: ["cwd", "workdir", "working_directory", "working-directory"]) ?? context.workingDirectory
        let eventId = SafeJSONObject.stringValue(in: dict, keys: ["event_id", "event-id", "eventId"])
        let turnId = SafeJSONObject.stringValue(in: dict, keys: ["turn_id", "turn-id", "turnId"])
        let toolId = SafeJSONObject.stringValue(in: dict, keys: ["call_id", "call-id", "tool_id", "tool-id", "tool_use_id", "tool-use-id"])
        let toolName = SafeJSONObject.stringValue(in: dict, keys: ["tool_name", "tool-name", "tool", "action"])
        let subagentId = SafeJSONObject.stringValue(in: dict, keys: ["subagent_id", "subagent-id", "agent_id", "agent-id"])

        let rawCommand = SafeJSONObject.stringValue(in: dict, keys: ["command"])
            ?? (dict["input"] as? [String: Any])?["command"] as? String
        let commandCategory = PrivacySafeClassifier.extractSafeCommandCategory(fromRawCommand: rawCommand)
            ?? SafeJSONObject.stringValue(in: dict, keys: ["command_category", "command-category"])

        let usage = SafeJSONObject.extractUsageMetrics(from: dict)

        let normalized = rawEvent.lowercased()
        switch normalized {
        case "session-start", "session_start", "sessionstart":
            let isResume = SafeJSONObject.boolValue(in: dict, keys: ["resumed"])
                || SafeJSONObject.stringValue(in: dict, keys: ["source"])?.lowercased() == "resume"
            return makeEvent(
                kind: isResume ? .sessionResume : .sessionStart,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                usage: usage, context: context
            )

        case "pre-tool-use", "pre_tool_use", "pretooluse", "tool-start", "tool_started":
            let hint = PrivacySafeClassifier.activityHint(toolName: toolName, commandCategoryHint: commandCategory)
            let editedCount = isEditTool(toolName) ? 1 : nil
            return makeEvent(
                kind: .toolStarted,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                activityHint: hint, editedFileCount: editedCount, usage: usage, context: context
            )

        case "post-tool-use", "post_tool_use", "posttooluse", "tool-end", "tool_finished":
            let exitCode = SafeJSONObject.intValue(in: dict, keys: ["exit_code", "exit-code", "exitCode"])
            let cancelled = SafeJSONObject.boolValue(in: dict, keys: ["cancelled", "aborted"])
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

        case "approval-requested", "approval_requested", "permission-request", "permission_request":
            let requestId = SafeJSONObject.stringValue(in: dict, keys: ["request_id", "request-id", "approval_id", "approval-id", "call_id", "call-id"])
            let unmatched = (requestId == nil)
            let label = permissionLabel(toolName: toolName, unmatched: unmatched)
            return makeEvent(
                kind: .approvalRequested,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                requestId: requestId, requestLabel: label, requestUnmatched: unmatched,
                usage: usage, context: context
            )

        case "approval-resolved", "approval_resolved", "permission-resolved":
            let requestId = SafeJSONObject.stringValue(in: dict, keys: ["request_id", "request-id", "approval_id", "approval-id", "call_id", "call-id"])
            return makeEvent(
                kind: .approvalResolved,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                requestId: requestId, usage: usage, context: context
            )

        case "agent-turn-complete", "turn-complete", "turn_completed", "stop":
            return makeEvent(
                kind: .turnCompleted,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                usage: usage, context: context
            )

        case "subagent-start", "subagent_start":
            return makeEvent(
                kind: .subagentStarted,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                usage: usage, context: context
            )

        case "subagent-stop", "subagent_stop", "subagent-end":
            return makeEvent(
                kind: .subagentFinished,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                usage: usage, context: context
            )

        case "context-compact", "context_compacted", "pre-compact":
            return makeEvent(
                kind: .contextCompacted,
                eventId: eventId, sessionId: sessionId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, subagentId: subagentId,
                usage: usage, context: context
            )

        case "session-end", "session_end", "sessionend":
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
            return "codex:\(proc.pid):\(proc.startSeconds):\(proc.startMicroseconds)"
        }
        return "codex:\(sessionId)"
    }

    private func isEditTool(_ toolName: String?) -> Bool {
        guard let lower = toolName?.lowercased() else { return false }
        return ["apply_patch", "patch", "edit", "write", "write_file", "edit_file"].contains(lower)
    }

    private func permissionLabel(toolName: String?, unmatched: Bool) -> String {
        if unmatched { return "Needs checking" }
        guard let toolName, !toolName.isEmpty else { return "Awaiting approval" }
        let lower = toolName.lowercased()
        if ["shell", "bash", "exec_command", "run_command"].contains(lower) { return "Awaiting command approval" }
        if ["apply_patch", "edit", "write"].contains(lower) { return "Awaiting edit approval" }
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
            provider: .codex,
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
