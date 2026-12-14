#if canImport(Darwin)
import Darwin
import Foundation

enum MacProcesses {
    static func snapshot() throws -> [LocalProcess] {
        let user = geteuid()
        let pidSize = MemoryLayout<pid_t>.stride
        let estimate = proc_listpids(UInt32(PROC_UID_ONLY), user, nil, 0)
        guard estimate > 0 else { throw DiscoveryError.listingFailed }
        var capacity = Int(estimate) / pidSize + 64

        for _ in 0..<4 {
            var pids = [pid_t](repeating: 0, count: capacity)
            let bytesRead = pids.withUnsafeMutableBytes { buffer in
                proc_listpids(UInt32(PROC_UID_ONLY), user, buffer.baseAddress, Int32(buffer.count))
            }
            guard bytesRead > 0 else { throw DiscoveryError.listingFailed }
            if Int(bytesRead) < capacity * pidSize {
                return pids.prefix(Int(bytesRead) / pidSize).compactMap { pid in
                    process(pid: pid, user: user)
                }
            }
            capacity *= 2
        }
        throw DiscoveryError.processListChanged
    }

    private static func process(pid: pid_t, user: uid_t) -> LocalProcess? {
        guard pid > 0,
              let info = processInfo(pid: pid),
              info.pbi_uid == user,
              info.pbi_status != UInt32(SZOMB),
              info.pbi_start_tvsec > 0
        else { return nil }

        let terminal = terminalName(info.e_tdev)

        // The SDK defines PROC_PIDPATHINFO_MAXSIZE as 4 * MAXPATHLEN in C.
        var pathBuffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = pathBuffer.withUnsafeMutableBytes { buffer in
            proc_pidpath(pid, buffer.baseAddress, UInt32(buffer.count))
        }
        guard length > 0 else { return nil }

        let boundedLength = min(Int(length), pathBuffer.count)
        let executablePath = String(
            decoding: pathBuffer.prefix(boundedLength).prefix { $0 != 0 },
            as: UTF8.self
        )

        // Skip expensive KERN_PROCARGS2 (up to 512KB alloc + env scan), PROC_PIDVNODEPATHINFO,
        // and 10-hop ancestor walks for non-TTY background daemons and non-agent executables,
        // while keeping lightweight LocalProcess metadata (parentPid + executablePath) for
        // hook ancestor resolution and `--explain` diagnostics.
        let shouldInspectDetails = SessionDiscovery.shouldInspectProcessDetails(
            executablePath: executablePath,
            terminal: terminal
        )

        let arguments: [String]
        let cwd: String?
        let terminalApp: SessionCandidate.TerminalApp?
        if shouldInspectDetails {
            let (args, envTerminalHint) = processArgumentsAndTerminalHint(pid: pid)
            arguments = args
            cwd = workingDirectory(pid: pid)
            if envTerminalHint == .tmux {
                terminalApp = .tmux
            } else {
                terminalApp = resolveTerminalApp(startingFromParent: pid_t(info.pbi_ppid), user: user) ?? envTerminalHint
            }

            // Re-verify process identity after inspecting path/argv/cwd to defend against PID reuse.
            guard let current = processInfo(pid: pid),
                  current.pbi_uid == user,
                  current.pbi_status != UInt32(SZOMB),
                  current.pbi_start_tvsec == info.pbi_start_tvsec,
                  current.pbi_start_tvusec == info.pbi_start_tvusec,
                  current.e_tdev == info.e_tdev
            else { return nil }
        } else {
            arguments = []
            cwd = nil
            terminalApp = nil
        }

        return LocalProcess(
            identity: .init(
                pid: pid,
                startSeconds: info.pbi_start_tvsec,
                startMicroseconds: info.pbi_start_tvusec
            ),
            parentPid: info.pbi_ppid > 0 ? Int32(info.pbi_ppid) : nil,
            executablePath: executablePath,
            arguments: arguments,
            terminal: terminal,
            workingDirectory: cwd,
            terminalApp: terminalApp
        )
    }

    private static func processInfo(pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let bytesRead = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        return bytesRead == size ? info : nil
    }

    /// Reads parent PID and short process name via `KERN_PROC_PID`, which remains readable even for
    /// root-owned intermediary processes like `/usr/bin/login` spawned by Apple Terminal and iTerm2.
    private static func kinfoParentAndName(pid: pid_t) -> (ppid: pid_t, name: String)? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var kinfo = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&mib, UInt32(mib.count), &kinfo, &size, nil, 0) == 0,
              size >= MemoryLayout<kinfo_proc>.size
        else {
            return nil
        }
        let ppid = kinfo.kp_eproc.e_ppid
        let name = withUnsafePointer(to: &kinfo.kp_proc.p_comm) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { cstr in
                String(cString: cstr)
            }
        }
        return (ppid: ppid, name: name)
    }

    private static func workingDirectory(pid: pid_t) -> String? {
        var vnodeInfo = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let bytesRead = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vnodeInfo, size)
        guard bytesRead == size else { return nil }
        return withUnsafePointer(to: &vnodeInfo.pvi_cdir.vip_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cstr in
                let value = String(cString: cstr)
                return value.isEmpty ? nil : value
            }
        }
    }

    /// Reads bounded argv strings and allowlisted terminal-host environment markers via KERN_PROCARGS2
    /// without ever storing prompt payloads or arbitrary environment secrets.
    private static func processArgumentsAndTerminalHint(pid: pid_t) -> ([String], SessionCandidate.TerminalApp?) {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return ([], nil)
        }

        // Allow large developer environments (Nix, Direnv, cloud credentials) while staying bounded.
        var bufferSize = min(max(size, 4096), 512 * 1024)
        var buffer = [UInt8]()
        var actualSize = 0
        var succeeded = false

        for _ in 0..<2 {
            buffer = [UInt8](repeating: 0, count: bufferSize)
            actualSize = bufferSize
            if sysctl(&mib, UInt32(mib.count), &buffer, &actualSize, nil, 0) == 0,
               actualSize > MemoryLayout<Int32>.size {
                succeeded = true
                break
            }
            if errno == ENOMEM && bufferSize < 1024 * 1024 {
                bufferSize = min(bufferSize * 2, 1024 * 1024)
                continue
            }
            break
        }
        guard succeeded else { return ([], nil) }

        let argc: Int32 = buffer.withUnsafeBytes { raw in
            raw.loadUnaligned(as: Int32.self)
        }
        guard argc > 0 else { return ([], nil) }

        var offset = MemoryLayout<Int32>.size
        // Skip exec_path (NUL-terminated)
        while offset < actualSize && buffer[offset] != 0 { offset += 1 }
        // Skip trailing NUL padding between exec_path and argv[0]
        while offset < actualSize && buffer[offset] == 0 { offset += 1 }

        var args: [String] = []
        let totalArgCount = Int(argc)
        args.reserveCapacity(min(totalArgCount, 32))

        // Walk all argc strings so offset lands cleanly at the start of the envp block.
        var parsedArgs = 0
        while offset < actualSize && parsedArgs < totalArgCount {
            let start = offset
            while offset < actualSize && buffer[offset] != 0 { offset += 1 }
            if parsedArgs < 32 {
                args.append(String(decoding: buffer[start..<offset], as: UTF8.self))
            }
            parsedArgs += 1
            offset += 1
        }

        // Inspect ONLY allowlisted terminal/IDE host env markers in envp; discard all other env vars.
        let allowedEnvKeys: Set<String> = [
            "TMUX", "KITTY_WINDOW_ID", "WEZTERM_PANE", "TERM_PROGRAM", "__CFBundleIdentifier"
        ]
        var hostEnv: [String: String] = [:]
        while offset < actualSize {
            while offset < actualSize && buffer[offset] == 0 { offset += 1 }
            if offset >= actualSize { break }
            let start = offset
            while offset < actualSize && buffer[offset] != 0 { offset += 1 }
            let entry = String(decoding: buffer[start..<offset], as: UTF8.self)
            if let eq = entry.firstIndex(of: "=") {
                let key = String(entry[..<eq])
                if allowedEnvKeys.contains(key) {
                    hostEnv[key] = String(entry[entry.index(after: eq)...])
                }
            }
            offset += 1
        }

        let envHint = SessionDiscovery.terminalApp(fromEnvironment: hostEnv)
        return (args, envHint)
    }

    private static func resolveTerminalApp(startingFromParent startPid: pid_t, user: uid_t) -> SessionCandidate.TerminalApp? {
        var currentPid = startPid
        var visited = Set<pid_t>()

        for _ in 0..<10 {
            guard currentPid > 1, visited.insert(currentPid).inserted else { break }

            // Try proc_pidpath first (works for user-owned ancestors like Terminal.app, iTerm2, IDEs).
            var pathBuffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let len = pathBuffer.withUnsafeMutableBytes { buf in
                proc_pidpath(currentPid, buf.baseAddress, UInt32(buf.count))
            }
            if len > 0 {
                let path = String(decoding: pathBuffer.prefix(min(Int(len), pathBuffer.count)).prefix { $0 != 0 }, as: UTF8.self)
                let name = URL(fileURLWithPath: path).lastPathComponent
                if let app = SessionDiscovery.terminalApp(fromProcessName: name) {
                    return app
                }
                if let app = SessionDiscovery.terminalApp(fromProcessName: path) {
                    return app
                }
            }

            // Walk to parent PID using proc_bsdinfo when permitted, or KERN_PROC_PID fallback so
            // root-owned `/usr/bin/login` never prematurely stops ancestor traversal.
            let nextParent: pid_t
            if let info = processInfo(pid: currentPid) {
                nextParent = pid_t(info.pbi_ppid)
            } else if let kinfo = kinfoParentAndName(pid: currentPid) {
                if let app = SessionDiscovery.terminalApp(fromProcessName: kinfo.name) {
                    return app
                }
                nextParent = kinfo.ppid
            } else {
                break
            }

            if nextParent <= 1 { break }
            currentPid = nextParent
        }
        return nil
    }

    private static func terminalName(_ device: UInt32) -> String? {
        // NODEV is (dev_t)-1 (UInt32.max), and 0 is never a valid controlling TTY.
        guard device != 0, device != UInt32.max else { return nil }
        var name = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard devname_r(dev_t(bitPattern: device), mode_t(S_IFCHR), &name, Int32(name.count)) != nil else {
            return nil
        }
        let rawName = String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        guard !rawName.isEmpty, rawName != "??" else { return nil }
        let fullPath = "/dev/" + rawName
        return SessionDiscovery.isValidTerminalPath(fullPath) ? fullPath : nil
    }
}
#endif
