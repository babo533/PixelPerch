import Foundation
import SessionDiscovery
#if canImport(Darwin)
import Darwin
#elseif os(Linux)
import Glibc
#endif

/// Verified tmux window/pane focus adapter (works on both macOS and Linux).
/// Maps the session's live TTY (`pane_tty`) to a unique tmux window & pane, switches to it
/// (including `switch-client` when moving across tmux sessions), auto-probes custom tmux sockets
/// when `PIXEL_PERCH_TMUX_SOCKET` is not specified, and optionally chains to an outer terminal
/// adapter (Apple Terminal / iTerm2) via `client_tty`.
public struct TmuxFocusAdapter: FocusAdapter {
    public let supportedApps: Set<SessionCandidate.TerminalApp> = [.tmux]
    private let runner: any CommandRunner
    private let tmuxExecutable: String?
    private let tmuxSocket: String?
    private let outerHostAdapters: [any FocusAdapter]

    public init(
        runner: any CommandRunner = ProcessCommandRunner(),
        tmuxExecutable: String? = nil,
        tmuxSocket: String? = ProcessInfo.processInfo.environment["PIXEL_PERCH_TMUX_SOCKET"],
        outerHostAdapters: [any FocusAdapter] = [
            AppleTerminalFocusAdapter(),
            ITerm2FocusAdapter(),
            WezTermFocusAdapter(),
            KittyFocusAdapter()
        ]
    ) {
        self.runner = runner
        self.tmuxExecutable = tmuxExecutable ?? Self.findExecutable(named: "tmux", candidates: [
            "/opt/homebrew/bin/tmux",
            "/usr/local/bin/tmux",
            "/usr/bin/tmux"
        ])
        if let socket = tmuxSocket, !socket.isEmpty {
            self.tmuxSocket = socket
        } else {
            self.tmuxSocket = nil
        }
        self.outerHostAdapters = outerHostAdapters
    }

    public func focus(target: FocusTarget) -> FocusOutcome {
        guard let tmux = tmuxExecutable else {
            return .unavailable(reason: "tmux executable was not found on PATH.")
        }
        guard let tty = target.terminal, SessionDiscovery.isValidTerminalPath(tty) else {
            return .unavailable(reason: "No verified tmux pane TTY is associated with this session.")
        }

        struct PaneMatch {
            let socketFlags: [String]
            let session: String
            let windowIndex: String
            let paneId: String
        }

        do {
            // Try configured socket / `$TMUX` first; if unavailable, auto-probe active sockets in `/tmp/tmux-<uid>/`.
            let candidateFlagSets: [[String]]
            if let socket = tmuxSocket {
                candidateFlagSets = [["-L", socket]]
            } else {
                var sets: [[String]] = [[]]
                for sockPath in Self.discoverUserTmuxSockets() {
                    sets.append(["-S", sockPath])
                }
                candidateFlagSets = sets
            }

            var matches: [PaneMatch] = []
            var seenPanes = Set<String>()
            var lastError: String?

            for flags in candidateFlagSets {
                let listResult = try runner.run(
                    executable: tmux,
                    arguments: flags + ["list-panes", "-a", "-F", "#{pane_tty}\t#{session_name}\t#{window_index}\t#{pane_id}"]
                )
                if listResult.exitCode != 0 {
                    let err = listResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !err.isEmpty { lastError = err }
                    continue
                }
                for line in listResult.stdout.split(separator: "\n", omittingEmptySubsequences: true) {
                    let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                    guard cols.count >= 4, cols[0] == tty else { continue }
                    let dedupKey = "\(cols[1]):\(cols[2]):\(cols[3]):\(cols[0])"
                    if seenPanes.insert(dedupKey).inserted {
                        matches.append(PaneMatch(socketFlags: flags, session: cols[1], windowIndex: cols[2], paneId: cols[3]))
                    }
                }
                // Stop searching additional sockets once we have found matching panes on the primary server
                if !matches.isEmpty && tmuxSocket == nil && flags.isEmpty {
                    break
                }
            }

            if matches.isEmpty {
                let suffix = lastError.map { " (\($0))" } ?? ""
                return .unavailable(reason: "No open tmux pane owns \(tty)\(suffix); left the current window untouched.")
            }
            if matches.count > 1 {
                return .ambiguous(reason: "Multiple tmux panes matched \(tty); left the current window untouched.")
            }

            let match = matches[0]
            let baseArgs = match.socketFlags
            let windowTarget = "\(match.session):\(match.windowIndex)"

            let winRes = try runner.run(
                executable: tmux,
                arguments: baseArgs + ["select-window", "-t", windowTarget]
            )
            guard winRes.exitCode == 0 else {
                return .unavailable(reason: "tmux select-window failed for \(windowTarget).")
            }

            let paneRes = try runner.run(
                executable: tmux,
                arguments: baseArgs + ["select-pane", "-t", match.paneId]
            )
            guard paneRes.exitCode == 0 else {
                return .unavailable(reason: "tmux select-pane failed for \(match.paneId).")
            }

            // Locate attached tmux clients (including optional activity timestamp & client PID for
            // multi-client prioritization and kitty PID matching), switch client if the target session
            // is detached, and chain to the outer terminal host holding that client.
            if let allClientsRes = try? runner.run(
                executable: tmux,
                arguments: baseArgs + ["list-clients", "-F", "#{client_tty}\t#{session_name}\t#{client_activity}\t#{client_pid}"]
            ), allClientsRes.exitCode == 0 {
                struct ClientInfo {
                    let tty: String
                    let session: String
                    let activity: Int64
                    let pid: Int32?
                }
                let clients: [ClientInfo] = allClientsRes.stdout
                    .split(separator: "\n", omittingEmptySubsequences: true)
                    .compactMap { line in
                        let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                        guard cols.count >= 2 else { return nil }
                        let ctty = cols[0].trimmingCharacters(in: .whitespacesAndNewlines)
                        guard SessionDiscovery.isValidTerminalPath(ctty) else { return nil }
                        let activity = cols.count >= 3 ? (Int64(cols[2].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) : 0
                        let clientPid = cols.count >= 4 ? Int32(cols[3].trimmingCharacters(in: .whitespacesAndNewlines)) : nil
                        return ClientInfo(tty: ctty, session: cols[1], activity: activity, pid: clientPid)
                    }

                let targetClients = clients
                    .filter { $0.session == match.session }
                    .sorted { $0.activity > $1.activity }

                let candidateClients: [ClientInfo]
                if !targetClients.isEmpty {
                    candidateClients = targetClients
                } else if let bestClient = clients.max(by: { $0.activity < $1.activity }) {
                    _ = try? runner.run(
                        executable: tmux,
                        arguments: baseArgs + ["switch-client", "-c", bestClient.tty, "-t", match.session]
                    )
                    candidateClients = [bestClient]
                } else {
                    candidateClients = []
                }

                for client in candidateClients {
                    let clientIdentity = client.pid.map {
                        SessionCandidate.ProcessIdentity(pid: $0, startSeconds: 0, startMicroseconds: 0)
                    }
                    for outer in outerHostAdapters {
                        for app in outer.supportedApps {
                            let outerTarget = FocusTarget(
                                agent: target.agent,
                                process: clientIdentity,
                                terminal: client.tty,
                                terminalApp: app,
                                workingDirectory: target.workingDirectory
                            )
                            if case let .focused(outerDest) = outer.focus(target: outerTarget) {
                                return .focused(destination: "tmux (\(windowTarget) \(match.paneId)) → \(outerDest)")
                            }
                        }
                    }
                }
            }

            return .focused(destination: "tmux (\(windowTarget) \(match.paneId))")
        } catch {
            return .unavailable(reason: "Could not invoke tmux: \(error.localizedDescription)")
        }
    }

    private static func discoverUserTmuxSockets() -> [String] {
        let uid = geteuid()
        let candidateDirs = ["/tmp/tmux-\(uid)", "/private/tmp/tmux-\(uid)"]
        var sockets: [String] = []
        let fm = FileManager.default
        for dir in candidateDirs {
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for entry in entries.sorted() {
                let full = URL(fileURLWithPath: dir).appendingPathComponent(entry).path
                var st = stat()
                if lstat(full, &st) == 0 && (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFSOCK) {
                    sockets.append(full)
                }
            }
        }
        return sockets
    }

    static func findExecutable(named name: String, candidates: [String]) -> String? {
        let fm = FileManager.default
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let full = URL(fileURLWithPath: String(dir)).appendingPathComponent(name).path
                if fm.isExecutableFile(atPath: full) {
                    return full
                }
            }
        }
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }
}

/// Verified kitty window focus adapter using `kitty @ ls` and `kitty @ focus-window`.
/// Matches strictly by verified PID (in window `pid` or `foreground_processes`) or unique cwd,
/// and raises the kitty macOS application window after CLI focus when running on macOS.
public struct KittyFocusAdapter: FocusAdapter {
    public let supportedApps: Set<SessionCandidate.TerminalApp> = [.kitty]
    private let runner: any CommandRunner
    private let kittyExecutable: String?
    private let isMacOS: Bool

    public init(
        runner: any CommandRunner = ProcessCommandRunner(),
        kittyExecutable: String? = nil,
        isMacOS: Bool = {
            #if os(macOS)
            return true
            #else
            return false
            #endif
        }()
    ) {
        self.runner = runner
        self.kittyExecutable = kittyExecutable ?? TmuxFocusAdapter.findExecutable(named: "kitty", candidates: [
            "/opt/homebrew/bin/kitty",
            "/Applications/kitty.app/Contents/MacOS/kitty",
            "/usr/local/bin/kitty",
            "/usr/bin/kitty"
        ])
        self.isMacOS = isMacOS
    }

    public func focus(target: FocusTarget) -> FocusOutcome {
        guard let kitty = kittyExecutable else {
            return .unavailable(reason: "kitty executable was not found on PATH.")
        }

        do {
            let lsResult = try runner.run(executable: kitty, arguments: ["@", "ls"])
            guard lsResult.exitCode == 0 else {
                return .unavailable(reason: "kitty remote control is unavailable (enable `allow_remote_control yes` in kitty.conf to focus tabs).")
            }
            guard let data = lsResult.stdout.data(using: .utf8),
                  let osWindows = try? JSONSerialization.jsonObject(with: data, options: []) as? [[String: Any]]
            else {
                return .unavailable(reason: "Could not parse `kitty @ ls` output.")
            }

            var pidMatches: [Int] = []
            var cwdMatches: [Int] = []

            for osWin in osWindows {
                let tabs = osWin["tabs"] as? [[String: Any]] ?? []
                for tab in tabs {
                    let windows = tab["windows"] as? [[String: Any]] ?? []
                    for win in windows {
                        guard let winId = win["id"] as? Int else { continue }
                        if let targetPid = target.process?.pid {
                            let directPid = (win["pid"] as? Int).map(Int32.init)
                            let fgProcs = win["foreground_processes"] as? [[String: Any]] ?? []
                            let fgMatch = fgProcs.contains { ($0["pid"] as? Int).map(Int32.init) == targetPid }
                            if directPid == targetPid || fgMatch {
                                pidMatches.append(winId)
                            }
                        }
                        if let cwd = target.workingDirectory, !cwd.isEmpty,
                           let winCwd = win["cwd"] as? String,
                           URL(fileURLWithPath: winCwd).standardizedFileURL.path == URL(fileURLWithPath: cwd).standardizedFileURL.path {
                            cwdMatches.append(winId)
                        }
                    }
                }
            }

            let chosen: [Int]
            if !pidMatches.isEmpty {
                chosen = pidMatches
            } else if target.process == nil {
                chosen = cwdMatches
            } else {
                chosen = []
            }

            if chosen.isEmpty {
                return .unavailable(reason: "No open kitty window matched this session; left the current window untouched.")
            }
            if chosen.count > 1 {
                return .ambiguous(reason: "Multiple kitty windows matched; left the current window untouched.")
            }

            let focusRes = try runner.run(executable: kitty, arguments: ["@", "focus-window", "--match", "id:\(chosen[0])"])
            guard focusRes.exitCode == 0 else {
                return .unavailable(reason: "kitty focus-window failed for id:\(chosen[0]).")
            }
            if isMacOS {
                let activateScript = """
                if application "kitty" is running then
                    tell application "kitty" to activate
                end if
                """
                _ = try? runner.run(executable: "/usr/bin/osascript", arguments: ["-e", activateScript])
            }
            return .focused(destination: "kitty (window \(chosen[0]))")
        } catch {
            return .unavailable(reason: "Could not invoke kitty: \(error.localizedDescription)")
        }
    }
}

/// Verified WezTerm pane focus adapter using `wezterm cli list --format json` and `wezterm cli activate-pane`.
/// Matches strictly by verified `tty_name` (never guessing from active tabs), and raises the
/// WezTerm macOS application window after CLI focus when running on macOS.
public struct WezTermFocusAdapter: FocusAdapter {
    public let supportedApps: Set<SessionCandidate.TerminalApp> = [.wezterm]
    private let runner: any CommandRunner
    private let weztermExecutable: String?
    private let isMacOS: Bool

    public init(
        runner: any CommandRunner = ProcessCommandRunner(),
        weztermExecutable: String? = nil,
        isMacOS: Bool = {
            #if os(macOS)
            return true
            #else
            return false
            #endif
        }()
    ) {
        self.runner = runner
        self.weztermExecutable = weztermExecutable ?? TmuxFocusAdapter.findExecutable(named: "wezterm", candidates: [
            "/opt/homebrew/bin/wezterm",
            "/Applications/WezTerm.app/Contents/MacOS/wezterm",
            "/usr/local/bin/wezterm",
            "/usr/bin/wezterm"
        ])
        self.isMacOS = isMacOS
    }

    public func focus(target: FocusTarget) -> FocusOutcome {
        guard let wezterm = weztermExecutable else {
            return .unavailable(reason: "wezterm executable was not found on PATH.")
        }
        guard let tty = target.terminal, SessionDiscovery.isValidTerminalPath(tty) else {
            return .unavailable(reason: "No verified TTY device is associated with this WezTerm session.")
        }

        do {
            let listResult = try runner.run(executable: wezterm, arguments: ["cli", "list", "--format", "json"])
            guard listResult.exitCode == 0 else {
                return .unavailable(reason: "WezTerm CLI could not reach a running WezTerm mux server.")
            }
            guard let data = listResult.stdout.data(using: .utf8),
                  let panes = try? JSONSerialization.jsonObject(with: data, options: []) as? [[String: Any]]
            else {
                return .unavailable(reason: "Could not parse `wezterm cli list --format json` output.")
            }

            var matchedPaneIds: [Int] = []
            for pane in panes {
                guard let paneId = pane["pane_id"] as? Int,
                      let paneTTY = pane["tty_name"] as? String,
                      paneTTY == tty
                else { continue }
                matchedPaneIds.append(paneId)
            }

            if matchedPaneIds.isEmpty {
                return .unavailable(reason: "No open WezTerm pane owns \(tty); left the current window untouched.")
            }
            if matchedPaneIds.count > 1 {
                return .ambiguous(reason: "Multiple WezTerm panes matched \(tty); left the current window untouched.")
            }

            let activateRes = try runner.run(
                executable: wezterm,
                arguments: ["cli", "activate-pane", "--pane-id", "\(matchedPaneIds[0])"]
            )
            guard activateRes.exitCode == 0 else {
                return .unavailable(reason: "wezterm activate-pane failed for pane \(matchedPaneIds[0]).")
            }
            if isMacOS {
                let activateScript = """
                if application "WezTerm" is running then
                    tell application "WezTerm" to activate
                end if
                """
                _ = try? runner.run(executable: "/usr/bin/osascript", arguments: ["-e", activateScript])
            }
            return .focused(destination: "WezTerm (pane \(matchedPaneIds[0]), \(tty))")
        } catch {
            return .unavailable(reason: "Could not invoke wezterm: \(error.localizedDescription)")
        }
    }
}
