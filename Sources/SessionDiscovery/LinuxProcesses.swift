#if os(Linux)
import Foundation
import Glibc

/// Linux `/proc` process scanner enabling live end-to-end discovery testing on Linux
/// (including real PTY sessions) alongside macOS Darwin discovery.
enum LinuxProcesses {
    static func snapshot() throws -> [LocalProcess] {
        let user = geteuid()
        let procURL = URL(fileURLWithPath: "/proc", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: procURL.path) else {
            throw DiscoveryError.listingFailed
        }

        let ticksPerSecond = max(1, UInt64(sysconf(Int32(_SC_CLK_TCK))))
        let bootTime = systemBootTimeSeconds()

        var results: [LocalProcess] = []
        for entry in entries {
            guard let pid = Int32(entry), pid > 0 else { continue }
            if let proc = inspect(pid: pid, user: user, ticksPerSecond: ticksPerSecond, bootTime: bootTime) {
                results.append(proc)
            }
        }
        return results
    }

    private struct StatInfo {
        let state: Character
        let ppid: Int32
        let ttyNr: Int32
        let startTicks: UInt64
    }

    private static func inspect(
        pid: Int32,
        user: uid_t,
        ticksPerSecond: UInt64,
        bootTime: UInt64
    ) -> LocalProcess? {
        let base = "/proc/\(pid)"
        guard processUID(base: base) == user,
              let stat = parseStat(base: base),
              stat.state != "Z",
              stat.startTicks > 0
        else { return nil }

        guard let executablePath = try? FileManager.default.destinationOfSymbolicLink(atPath: "\(base)/exe"),
              !executablePath.isEmpty
        else { return nil }

        // Linux appends " (deleted)" if the binary was replaced while running.
        let cleanedExe = executablePath.hasSuffix(" (deleted)")
            ? String(executablePath.dropLast(" (deleted)".count))
            : executablePath

        let terminal = resolveTerminal(base: base, ttyNr: stat.ttyNr)
        let arguments = readCmdline(base: base)
        let cwd = try? FileManager.default.destinationOfSymbolicLink(atPath: "\(base)/cwd")
        let terminalApp = resolveTerminalApp(startingFromParent: stat.ppid)

        // Re-verify process identity to defend against PID reuse.
        guard processUID(base: base) == user,
              let current = parseStat(base: base),
              current.state != "Z",
              current.startTicks == stat.startTicks,
              current.ttyNr == stat.ttyNr
        else { return nil }

        let startSeconds = bootTime + (stat.startTicks / ticksPerSecond)
        let remainderTicks = stat.startTicks % ticksPerSecond
        let startMicroseconds = (remainderTicks * 1_000_000) / ticksPerSecond

        return LocalProcess(
            identity: .init(
                pid: pid,
                startSeconds: startSeconds,
                startMicroseconds: startMicroseconds
            ),
            parentPid: stat.ppid > 0 ? stat.ppid : nil,
            executablePath: cleanedExe,
            arguments: arguments,
            terminal: terminal,
            workingDirectory: cwd,
            terminalApp: terminalApp
        )
    }

    private static func processUID(base: String) -> uid_t? {
        var st = stat()
        guard Glibc.lstat(base, &st) == 0 else { return nil }
        return st.st_uid
    }

    private static func parseStat(base: String) -> StatInfo? {
        guard let raw = try? String(contentsOfFile: "\(base)/stat", encoding: .utf8),
              let closeParen = raw.lastIndex(of: ")")
        else { return nil }

        let afterComm = raw[raw.index(after: closeParen)...].trimmingCharacters(in: .whitespacesAndNewlines)
        let fields = afterComm.split(separator: " ")
        // After `comm)`: [0]=state, [1]=ppid, [2]=pgrp, [3]=session, [4]=tty_nr, ..., [19]=starttime
        guard fields.count > 19,
              let state = fields[0].first,
              let ppid = Int32(fields[1]),
              let ttyNr = Int32(fields[4]),
              let startTicks = UInt64(fields[19])
        else { return nil }

        return StatInfo(state: state, ppid: ppid, ttyNr: ttyNr, startTicks: startTicks)
    }

    private static func resolveTerminal(base: String, ttyNr: Int32) -> String? {
        guard ttyNr != 0 else { return nil }

        // Linux dev_t encoding for tty_nr: major = (tty_nr >> 8) & 0xfff, minor = (tty_nr & 0xff) | ((tty_nr >> 12) & 0xfff00)
        let raw = UInt32(bitPattern: ttyNr)
        let major = (raw >> 8) & 0xfff
        let minor = (raw & 0xff) | ((raw >> 12) & 0xfff00)

        // Unix98 PTY slaves use major 136..143 -> /dev/pts/<minor>
        if (136...143).contains(major) {
            let candidate = "/dev/pts/\(minor)"
            return SessionDiscovery.isValidTerminalPath(candidate) ? candidate : nil
        }

        // Virtual consoles use major 4 -> /dev/tty<minor>
        if major == 4 && minor > 0 {
            let candidate = "/dev/tty\(minor)"
            return SessionDiscovery.isValidTerminalPath(candidate) ? candidate : nil
        }

        // Fallback: inspect fd/0 symlink if it points to a valid tty/pts device
        if let fd0 = try? FileManager.default.destinationOfSymbolicLink(atPath: "\(base)/fd/0"),
           SessionDiscovery.isValidTerminalPath(fd0) {
            return fd0
        }
        return nil
    }

    private static func readCmdline(base: String) -> [String] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: "\(base)/cmdline")),
              !data.isEmpty
        else { return [] }

        let capped = data.prefix(16 * 1024)
        var args: [String] = []
        var current: [UInt8] = []
        for byte in capped {
            if byte == 0 {
                if !current.isEmpty || !args.isEmpty {
                    args.append(String(decoding: current, as: UTF8.self))
                    current.removeAll(keepingCapacity: true)
                    if args.count >= 32 { break }
                }
            } else {
                current.append(byte)
            }
        }
        if !current.isEmpty && args.count < 32 {
            args.append(String(decoding: current, as: UTF8.self))
        }
        // Remove trailing empty element produced by final NUL terminator
        while args.last?.isEmpty == true {
            args.removeLast()
        }
        return args
    }

    private static func resolveTerminalApp(startingFromParent startPid: Int32) -> SessionCandidate.TerminalApp? {
        var currentPid = startPid
        var visited = Set<Int32>()

        for _ in 0..<8 {
            guard currentPid > 1, visited.insert(currentPid).inserted else { break }
            let base = "/proc/\(currentPid)"
            if let exe = try? FileManager.default.destinationOfSymbolicLink(atPath: "\(base)/exe") {
                let name = URL(fileURLWithPath: exe).lastPathComponent
                if let app = SessionDiscovery.terminalApp(fromProcessName: name) {
                    return app
                }
            }
            if let comm = try? String(contentsOfFile: "\(base)/comm", encoding: .utf8) {
                let clean = comm.trimmingCharacters(in: .whitespacesAndNewlines)
                if let app = SessionDiscovery.terminalApp(fromProcessName: clean) {
                    return app
                }
            }
            guard let stat = parseStat(base: base), stat.ppid > 1 else { break }
            currentPid = stat.ppid
        }

        // Fallback for single-instance daemon terminals (kitty, WezTerm, tmux) via child env markers
        if let envData = try? Data(contentsOf: URL(fileURLWithPath: "/proc/\(startPid)/environ")) {
            let entries = envData.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
            if entries.contains(where: { $0.hasPrefix("TMUX=") }) { return .tmux }
            if entries.contains(where: { $0.hasPrefix("KITTY_WINDOW_ID=") }) { return .kitty }
            if entries.contains(where: { $0.hasPrefix("WEZTERM_PANE=") }) { return .wezterm }
        }
        return nil
    }

    private static func systemBootTimeSeconds() -> UInt64 {
        guard let statFile = try? String(contentsOfFile: "/proc/stat", encoding: .utf8) else { return 0 }
        for line in statFile.split(separator: "\n") where line.hasPrefix("btime ") {
            if let value = UInt64(line.dropFirst(6).trimmingCharacters(in: .whitespaces)) {
                return value
            }
        }
        return 0
    }
}
#endif
