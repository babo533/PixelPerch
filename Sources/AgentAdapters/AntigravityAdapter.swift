import Foundation
import SessionCore
import SessionDiscovery

/// Translates Antigravity CLI and Antigravity IDE lifecycle hook payloads (`hooks.json` camelCase format)
/// into the shared privacy-safe `SessionEvent` model.
/// Never stores `lastUserInput`, `transcriptPath`, raw shell commands, or tool outputs.
public struct AntigravityAdapter: AgentAdapter {
    public let provider: SessionCandidate.Agent = .antigravity

    public init() {}

    public func translate(payload: Data, context: HookLaunchContext = HookLaunchContext()) throws -> SessionEvent {
        let dict = try SafeJSONObject.parse(payload)
        guard let rawEvent = SafeJSONObject.stringValue(in: dict, keys: ["hookEventName", "hook_event_name", "event", "type"]) else {
            throw AdapterError.missingEventName
        }

        let conversationId = SafeJSONObject.stringValue(in: dict, keys: ["conversationId", "session_id", "sessionId"])
            ?? "antigravity-session"
        let launchId = SafeJSONObject.stringValue(in: dict, keys: ["launchId", "launch_id"])
            ?? "antigravity:\(conversationId)"

        let workspacePaths = dict["workspacePaths"] as? [String]
        let cwd = SafeJSONObject.stringValue(in: dict, keys: ["cwd", "workingDirectory"])
            ?? workspacePaths?.first
            ?? context.workingDirectory

        // Detect whether this hook came from Antigravity IDE vs Antigravity CLI using artifact/transcript path hint
        // without storing the transcript path itself.
        let inferredApp = inferHostApp(dict: dict) ?? context.terminalApp ?? .antigravityIDE

        let eventId = SafeJSONObject.stringValue(in: dict, keys: ["eventId", "event_id"])
        let stepIdx = SafeJSONObject.intValue(in: dict, keys: ["stepIdx", "invocationNum"])
        let turnId = SafeJSONObject.stringValue(in: dict, keys: ["turnId", "turn_id"])
            ?? stepIdx.map { "step-\($0)" }

        let toolCall = dict["toolCall"] as? [String: Any]
        let toolId = SafeJSONObject.stringValue(in: toolCall ?? [:], keys: ["id"])
            ?? SafeJSONObject.stringValue(in: dict, keys: ["toolId", "tool_id"])
        let toolName = SafeJSONObject.stringValue(in: toolCall ?? [:], keys: ["name"])
            ?? SafeJSONObject.stringValue(in: dict, keys: ["toolName", "tool_name"])
        let toolArgs = toolCall?["args"] as? [String: Any]
        let rawCommand = (toolArgs?["CommandLine"] as? String) ?? (toolArgs?["command"] as? String)
        let commandCategory = PrivacySafeClassifier.extractSafeCommandCategory(fromRawCommand: rawCommand)
            ?? SafeJSONObject.stringValue(in: dict, keys: ["commandCategory", "command_category"])

        let usage = SafeJSONObject.extractUsageMetrics(from: dict)

        let normalized = rawEvent.lowercased()
        switch normalized {
        case "sessionstart", "session_start":
            return makeEvent(
                kind: .sessionStart,
                eventId: eventId, sessionId: conversationId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, hostApp: inferredApp,
                usage: usage, context: context
            )

        case "preinvocation", "pre_invocation":
            return makeEvent(
                kind: .activity,
                eventId: eventId, sessionId: conversationId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, hostApp: inferredApp,
                activityHint: .thinking, usage: usage, context: context
            )

        case "pretooluse", "pre_tool_use":
            let hint = classifyAntigravityTool(toolName: toolName, commandCategory: commandCategory)
            let editedCount = isAntigravityEditTool(toolName) ? 1 : nil
            if toolName?.lowercased() == "ask_question" {
                return makeEvent(
                    kind: .approvalRequested,
                    eventId: eventId, sessionId: conversationId, launchId: launchId,
                    cwd: cwd, turnId: turnId, toolId: toolId, hostApp: inferredApp,
                    requestId: toolId,
                    requestLabel: "Awaiting input",
                    requestUnmatched: toolId == nil,
                    usage: usage, context: context
                )
            }
            return makeEvent(
                kind: .toolStarted,
                eventId: eventId, sessionId: conversationId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, hostApp: inferredApp,
                activityHint: hint, editedFileCount: editedCount, usage: usage, context: context
            )

        case "posttooluse", "post_tool_use":
            if toolName?.lowercased() == "ask_question" {
                return makeEvent(
                    kind: .approvalResolved,
                    eventId: eventId, sessionId: conversationId, launchId: launchId,
                    cwd: cwd, turnId: turnId, toolId: toolId, hostApp: inferredApp,
                    requestId: toolId, usage: usage, context: context
                )
            }
            let errorText = SafeJSONObject.stringValue(in: dict, keys: ["error"])
            let exitCode = (errorText == nil) ? 0 : 1
            let outcome = PrivacySafeClassifier.verifiedOutcome(
                toolName: toolName,
                commandCategoryHint: commandCategory,
                exitCode: exitCode,
                cancelled: false
            )
            return makeEvent(
                kind: .toolFinished,
                eventId: eventId, sessionId: conversationId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, hostApp: inferredApp,
                verifiedOutcome: outcome, usage: usage, context: context
            )

        case "postinvocation", "post_invocation":
            return makeEvent(
                kind: .activity,
                eventId: eventId, sessionId: conversationId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, hostApp: inferredApp,
                activityHint: .thinking, usage: usage, context: context
            )

        case "stop":
            let reason = SafeJSONObject.stringValue(in: dict, keys: ["terminationReason"])?.uppercased()
            if reason == "USER_CANCELED" {
                return makeEvent(
                    kind: .toolFinished,
                    eventId: eventId, sessionId: conversationId, launchId: launchId,
                    cwd: cwd, turnId: turnId, toolId: toolId, hostApp: inferredApp,
                    verifiedOutcome: .cancelled, usage: usage, context: context
                )
            }
            return makeEvent(
                kind: .turnCompleted,
                eventId: eventId, sessionId: conversationId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, hostApp: inferredApp,
                usage: usage, context: context
            )

        case "sessionend", "session_end":
            return makeEvent(
                kind: .sessionEnded,
                eventId: eventId, sessionId: conversationId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, hostApp: inferredApp,
                usage: usage, context: context
            )

        default:
            return makeEvent(
                kind: .activity,
                eventId: eventId, sessionId: conversationId, launchId: launchId,
                cwd: cwd, turnId: turnId, toolId: toolId, hostApp: inferredApp,
                activityHint: .thinking, usage: usage, context: context
            )
        }
    }

    private func inferHostApp(dict: [String: Any]) -> SessionCandidate.TerminalApp? {
        let hintPath = SafeJSONObject.stringValue(in: dict, keys: ["artifactDirectoryPath", "transcriptPath"])?.lowercased() ?? ""
        if hintPath.contains("antigravity-ide") || hintPath.contains("/antigravity/") {
            return .antigravityIDE
        }
        return nil
    }

    private func classifyAntigravityTool(toolName: String?, commandCategory: String?) -> ActivityHint {
        if let lower = toolName?.lowercased() {
            if ["replace_file_content", "multi_replace_file_content", "write_to_file"].contains(lower) {
                return .editingFiles(count: 1)
            }
            if ["view_file", "view_file_outline", "view_code_item"].contains(lower) {
                return .readingCode
            }
            if ["grep_search", "find_by_name", "list_dir"].contains(lower) {
                return .searching
            }
        }
        return PrivacySafeClassifier.activityHint(toolName: toolName, commandCategoryHint: commandCategory)
    }

    private func isAntigravityEditTool(_ toolName: String?) -> Bool {
        guard let lower = toolName?.lowercased() else { return false }
        return ["replace_file_content", "multi_replace_file_content", "write_to_file", "edit", "write"].contains(lower)
    }

    private func makeEvent(
        kind: SessionEventKind,
        eventId: String?,
        sessionId: String,
        launchId: String,
        cwd: String?,
        turnId: String?,
        toolId: String?,
        hostApp: SessionCandidate.TerminalApp,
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
            provider: .antigravity,
            sessionId: sessionId,
            launchId: launchId,
            kind: kind,
            timestamp: context.timestamp,
            process: context.process,
            terminal: context.terminal,
            terminalApp: hostApp,
            workingDirectory: cwd,
            turnId: turnId,
            toolId: toolId,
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
