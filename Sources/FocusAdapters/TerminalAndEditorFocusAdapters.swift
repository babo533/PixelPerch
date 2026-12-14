import Foundation
import SessionDiscovery

/// Verified Apple Terminal tab focus adapter.
/// Resolves tabs strictly by live TTY device path across all Terminal windows (even after tabs move windows).
/// Never guesses from window title, active window, or working directory.
public struct AppleTerminalFocusAdapter: FocusAdapter {
    public let supportedApps: Set<SessionCandidate.TerminalApp> = [.appleTerminal]
    private let runner: any CommandRunner
    private let isMacOS: Bool

    public init(
        runner: any CommandRunner = ProcessCommandRunner(),
        isMacOS: Bool = {
            #if os(macOS)
            return true
            #else
            return false
            #endif
        }()
    ) {
        self.runner = runner
        self.isMacOS = isMacOS
    }

    public func focus(target: FocusTarget) -> FocusOutcome {
        guard isMacOS else {
            return .unavailable(reason: "Apple Terminal tab focus requires macOS.")
        }
        guard let tty = target.terminal, SessionDiscovery.isValidTerminalPath(tty) else {
            return .unavailable(reason: "No verified TTY device is associated with this session.")
        }

        let script = Self.appleScript(forTTY: tty)
        do {
            let result = try runner.run(executable: "/usr/bin/osascript", arguments: ["-e", script])
            let combinedErr = result.stderr.lowercased()
            if combinedErr.contains("-1743") || combinedErr.contains("not authorized") || combinedErr.contains("automation") {
                return .permissionDenied(
                    guidance: "Allow Pixel Perch to control Terminal in System Settings -> Privacy & Security -> Automation. Session tracking continues without it."
                )
            }

            let out = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if out.hasPrefix("FOCUSED:") {
                let detail = String(out.dropFirst("FOCUSED:".count))
                return .focused(destination: "Apple Terminal (\(detail))")
            }
            if out == "AMBIGUOUS" {
                return .ambiguous(reason: "Multiple Apple Terminal tabs matched \(tty); left the current window untouched.")
            }
            if out == "NOT_RUNNING" {
                return .unavailable(reason: "Apple Terminal is not currently running.")
            }
            if out == "NOT_FOUND" {
                return .unavailable(reason: "No open Apple Terminal tab owns \(tty); left the current window untouched.")
            }
            return .unavailable(reason: "Could not verify Apple Terminal tab for \(tty) (exit \(result.exitCode)).")
        } catch {
            return .unavailable(reason: "Could not invoke osascript: \(error.localizedDescription)")
        }
    }

    static func appleScript(forTTY tty: String) -> String {
        let escaped = escapeAppleScriptString(tty)
        return """
        if application "Terminal" is running then
            tell application "Terminal"
                set targetTTY to "\(escaped)"
                set matches to {}
                repeat with w in windows
                    repeat with t in tabs of w
                        if (tty of t) is targetTTY then
                            set end of matches to {w, t}
                        end if
                    end repeat
                end repeat
                if (count of matches) is 0 then
                    return "NOT_FOUND"
                else if (count of matches) > 1 then
                    return "AMBIGUOUS"
                else
                    set matchedWindow to item 1 of item 1 of matches
                    set matchedTab to item 2 of item 1 of matches
                    set selected tab of matchedWindow to matchedTab
                    set index of matchedWindow to 1
                    activate
                    return "FOCUSED:" & targetTTY
                end if
            end tell
        else
            return "NOT_RUNNING"
        end if
        """
    }
}

/// Verified iTerm2 tab/pane focus adapter matching strictly by session TTY.
public struct ITerm2FocusAdapter: FocusAdapter {
    public let supportedApps: Set<SessionCandidate.TerminalApp> = [.iTerm2]
    private let runner: any CommandRunner
    private let isMacOS: Bool

    public init(
        runner: any CommandRunner = ProcessCommandRunner(),
        isMacOS: Bool = {
            #if os(macOS)
            return true
            #else
            return false
            #endif
        }()
    ) {
        self.runner = runner
        self.isMacOS = isMacOS
    }

    public func focus(target: FocusTarget) -> FocusOutcome {
        guard isMacOS else {
            return .unavailable(reason: "iTerm2 session focus requires macOS.")
        }
        guard let tty = target.terminal, SessionDiscovery.isValidTerminalPath(tty) else {
            return .unavailable(reason: "No verified TTY device is associated with this session.")
        }

        let script = Self.appleScript(forTTY: tty)

        do {
            let result = try runner.run(executable: "/usr/bin/osascript", arguments: ["-e", script])
            let combinedErr = result.stderr.lowercased()
            if combinedErr.contains("-1743") || combinedErr.contains("not authorized") || combinedErr.contains("automation") {
                return .permissionDenied(
                    guidance: "Allow Pixel Perch to control iTerm2 in System Settings -> Privacy & Security -> Automation."
                )
            }
            let out = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if out.hasPrefix("FOCUSED:") {
                return .focused(destination: "iTerm2 (\(tty))")
            }
            if out == "AMBIGUOUS" {
                return .ambiguous(reason: "Multiple iTerm2 sessions matched \(tty); left the current window untouched.")
            }
            if out == "NOT_RUNNING" {
                return .unavailable(reason: "iTerm2 is not currently running.")
            }
            return .unavailable(reason: "No open iTerm2 session owns \(tty); left the current window untouched.")
        } catch {
            return .unavailable(reason: "Could not invoke osascript: \(error.localizedDescription)")
        }
    }

    static func appleScript(forTTY tty: String) -> String {
        let escaped = escapeAppleScriptString(tty)
        return """
        if application "iTerm2" is running then
            tell application "iTerm2"
                set targetTTY to "\(escaped)"
                set matches to {}
                repeat with w in windows
                    repeat with t in tabs of w
                        repeat with s in sessions of t
                            if (tty of s) is targetTTY then
                                set end of matches to {w, t, s}
                            end if
                        end repeat
                    end repeat
                end repeat
                if (count of matches) is 0 then
                    return "NOT_FOUND"
                else if (count of matches) > 1 then
                    return "AMBIGUOUS"
                else
                    set matchedWindow to item 1 of item 1 of matches
                    set matchedTab to item 2 of item 1 of matches
                    set matchedSession to item 3 of item 1 of matches
                    select matchedWindow
                    select matchedTab
                    select matchedSession
                    activate
                    return "FOCUSED:" & targetTTY
                end if
            end tell
        else
            return "NOT_RUNNING"
        end if
        """
    }
}

/// Verified IDE window focus adapter supporting Antigravity IDE, Cursor, VS Code, and Windsurf.
/// Matches an open window strictly by verified workspace folder name (refusing to guess if 0 or >1 windows match).
public struct EditorFocusAdapter: FocusAdapter {
    public let supportedApps: Set<SessionCandidate.TerminalApp> = [
        .antigravityIDE, .vscode, .cursor, .windsurf
    ]
    private let runner: any CommandRunner
    private let isMacOS: Bool

    public init(
        runner: any CommandRunner = ProcessCommandRunner(),
        isMacOS: Bool = {
            #if os(macOS)
            return true
            #else
            return false
            #endif
        }()
    ) {
        self.runner = runner
        self.isMacOS = isMacOS
    }

    public func focus(target: FocusTarget) -> FocusOutcome {
        guard isMacOS else {
            return .unavailable(reason: "\(target.terminalApp.displayName) window focus requires macOS.")
        }
        guard let cwd = target.workingDirectory, !cwd.isEmpty,
              let workspaceName = SessionCandidate.deriveProjectName(from: cwd),
              workspaceName != "~"
        else {
            return .unavailable(reason: "No verified workspace path is available for \(target.terminalApp.displayName); refusing to guess a window.")
        }

        let processName = Self.macOSProcessName(for: target.terminalApp)
        let script = Self.appleScript(processName: processName, workspaceName: workspaceName)

        do {
            let result = try runner.run(executable: "/usr/bin/osascript", arguments: ["-e", script])
            let combinedErr = result.stderr.lowercased()
            if combinedErr.contains("-1743") || combinedErr.contains("-25211") || combinedErr.contains("not allowed assistive") || combinedErr.contains("not authorized") {
                return .permissionDenied(
                    guidance: "Allow Pixel Perch Automation/Accessibility access for \(target.terminalApp.displayName) in System Settings -> Privacy & Security. Session tracking works without it."
                )
            }
            let out = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if out.hasPrefix("FOCUSED:") {
                return .focused(destination: "\(target.terminalApp.displayName) (\(workspaceName))")
            }
            if out == "AMBIGUOUS" {
                return .ambiguous(reason: "Multiple \(target.terminalApp.displayName) windows match '\(workspaceName)'; left the current window untouched.")
            }
            if out == "NOT_RUNNING" {
                return .unavailable(reason: "\(target.terminalApp.displayName) is not currently running.")
            }
            return .unavailable(reason: "No \(target.terminalApp.displayName) window matched workspace '\(workspaceName)'; left the current window untouched.")
        } catch {
            return .unavailable(reason: "Could not invoke osascript: \(error.localizedDescription)")
        }
    }

    static func appleScript(processName: String, workspaceName: String) -> String {
        let escapedApp = escapeAppleScriptString(processName)
        let escapedWorkspace = escapeAppleScriptString(workspaceName)
        // Match exact workspace token in System Events window titles for the specific IDE process.
        // Only raise the window when there is exactly 1 verified match.
        return """
        tell application "System Events"
            if not (exists process "\(escapedApp)") then
                return "NOT_RUNNING"
            end if
            tell process "\(escapedApp)"
                set matchedWindows to {}
                repeat with w in windows
                    set wTitle to name of w
                    if wTitle is "\(escapedWorkspace)" or wTitle contains "— \(escapedWorkspace)" or wTitle contains "- \(escapedWorkspace)" or wTitle starts with "\(escapedWorkspace) " then
                        set end of matchedWindows to w
                    end if
                end repeat
                if (count of matchedWindows) is 0 then
                    return "NOT_FOUND"
                else if (count of matchedWindows) > 1 then
                    return "AMBIGUOUS"
                else
                    perform action "AXRaise" of item 1 of matchedWindows
                    set frontmost to true
                    return "FOCUSED:\(escapedWorkspace)"
                end if
            end tell
        end tell
        """
    }

    public static func macOSProcessName(for app: SessionCandidate.TerminalApp) -> String {
        switch app {
        case .antigravityIDE: return "Antigravity"
        case .cursor: return "Cursor"
        case .vscode: return "Code"
        case .windsurf: return "Windsurf"
        default: return app.displayName
        }
    }
}

func escapeAppleScriptString(_ value: String) -> String {
    value
        .replacingOccurrences(of: "\0", with: "")
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
        .replacingOccurrences(of: "\r", with: "\\r")
        .replacingOccurrences(of: "\n", with: "\\n")
}
