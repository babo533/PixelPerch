import Darwin
import Foundation

enum MacProcesses {
    enum ScanError: LocalizedError {
        case listingFailed
        case processListChanged

        var errorDescription: String? {
            switch self {
            case .listingFailed: "Could not list processes for the current user."
            case .processListChanged: "The process list changed during discovery. Try again."
            }
        }
    }

    static func snapshot() throws -> [LocalProcess] {
        let user = geteuid()
        let pidSize = MemoryLayout<pid_t>.stride
        let estimate = proc_listpids(UInt32(PROC_UID_ONLY), user, nil, 0)
        guard estimate > 0 else { throw ScanError.listingFailed }
        var capacity = Int(estimate) / pidSize + 64

        for _ in 0..<4 {
            var pids = [pid_t](repeating: 0, count: capacity)
            let bytesRead = pids.withUnsafeMutableBytes { buffer in
                proc_listpids(UInt32(PROC_UID_ONLY), user, buffer.baseAddress, Int32(buffer.count))
            }
            guard bytesRead > 0 else { throw ScanError.listingFailed }
            if Int(bytesRead) < capacity * pidSize {
                return pids.prefix(Int(bytesRead) / pidSize).compactMap { pid in
                    process(pid: pid, user: user)
                }
            }
            capacity *= 2
        }
        throw ScanError.processListChanged
    }

    private static func process(pid: pid_t, user: uid_t) -> LocalProcess? {
        guard pid > 0,
              let info = processInfo(pid: pid), info.pbi_uid == user,
              info.pbi_start_tvsec > 0, let terminal = terminalName(info.e_tdev)
        else { return nil }

        // The SDK defines PROC_PIDPATHINFO_MAXSIZE as 4 * MAXPATHLEN in C.
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = path.withUnsafeMutableBytes { buffer in
            proc_pidpath(pid, buffer.baseAddress, UInt32(buffer.count))
        }
        guard length > 0,
              let current = processInfo(pid: pid), current.pbi_uid == user,
              current.pbi_start_tvsec == info.pbi_start_tvsec,
              current.pbi_start_tvusec == info.pbi_start_tvusec,
              current.e_tdev == info.e_tdev
        else { return nil }

        return LocalProcess(
            identity: .init(pid: pid, startSeconds: info.pbi_start_tvsec,
                            startMicroseconds: info.pbi_start_tvusec),
            executablePath: String(decoding: path.prefix { $0 != 0 }, as: UTF8.self),
            terminal: terminal
        )
    }

    private static func processInfo(pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let bytesRead = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        return bytesRead == size ? info : nil
    }

    private static func terminalName(_ device: UInt32) -> String? {
        guard device != UInt32.max else { return nil }
        var name = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard devname_r(dev_t(bitPattern: device), mode_t(S_IFCHR), &name, Int32(name.count)) != nil else {
            return nil
        }
        return "/dev/" + String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}
