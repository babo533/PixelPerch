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

        let arguments = processArguments(pid: pid)
        let cwd = workingDirectory(pid: pid)
        let terminalApp = resolveTerminalApp(startingFromParent: pid_t(info.pbi_ppid), user: user)

        // Re-verify process identity after inspecting path/argv/cwd to defend against PID reuse.
        guard let current = processInfo(pid: pid),
              current.pbi_uid == user,
              current.pbi_status != UInt32(SZOMB),
              current.pbi_start_tvsec == info.pbi_start_tvsec,
              current.pbi_start_tvusec == info.pbi_start_tvusec,
              current.e_tdev == info.e_tdev
        else { return nil }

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

    /// Reads bounded argv strings via KERN_PROCARGS2 so Node/Bun wrappers and non-interactive
    /// flags (`-p`, `exec`, `--version`) can be classified without storing prompt payloads.
    private static func processArguments(pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return []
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
        guard succeeded else { return [] }

        let argc: Int32 = buffer.withUnsafeBytes { raw in
            raw.load(as: Int32.self)
        }
        guard argc > 0 else { return [] }

        var offset = MemoryLayout<Int32>.size
        // Skip exec_path (NUL-terminated)
        while offset < actualSize && buffer[offset] != 0 { offset += 1 }
        // Skip trailing NUL padding between exec_path and argv[0]
        while offset < actualSize && buffer[offset] == 0 { offset += 1 }

        var args: [String] = []
        let maxArgs = min(Int(argc), 32)
        args.reserveCapacity(maxArgs)

        while offset < actualSize && args.count < maxArgs {
            let start = offset
            while offset < actualSize && buffer[offset] != 0 { offset += 1 }
            let arg = String(decoding: buffer[start..<offset], as: UTF8.self)
            args.append(arg)
            offset += 1
        }
        return args
    }

    private static func resolveTerminalApp(startingFromParent startPid: pid_t, user: uid_t) -> SessionCandidate.TerminalApp? {
        var currentPid = startPid
        var visited = Set<pid_t>()

        for _ in 0..<8 {
            guard currentPid > 1, visited.insert(currentPid).inserted else { break }
            guard let info = processInfo(pid: currentPid) else { break }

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

            if info.pbi_ppid <= 1 { break }
            currentPid = pid_t(info.pbi_ppid)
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
