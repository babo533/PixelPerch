import Foundation
import PerchCLI
import SessionDiscovery

#if canImport(Darwin)
import Darwin
#elseif os(Linux)
import Glibc
#endif

let stdoutIsTTY = isatty(STDOUT_FILENO) != 0
let rawArgs = Array(CommandLine.arguments.dropFirst())

var forceJSON = false
var forceHuman = false
var explain = false
var noColor = false
var watchArgs: [String] = []

var i = 0
while i < rawArgs.count {
    let arg = rawArgs[i]
    switch arg {
    case "-h", "--help":
        let help = """
        Usage: perch-discover [--json] [--human] [--explain] [--watch [seconds]] [--iterations N] [--no-color]

        Read-only discovery probe for live interactive Claude Code, Codex CLI,
        and Antigravity sessions owned by the current user.

        Options:
          --json              Force JSON output (default when stdout is piped)
          --human             Force human-readable output (default on an interactive TTY)
          --explain           Include diagnostics explaining matched and skipped processes
          --watch [seconds]   Continuously refresh discovery (default: 2s)
          --iterations N      Stop after N watch ticks
          --no-color          Disable ANSI colors (also respects NO_COLOR)
          -V, --version       Show version
          -h, --help          Show this help message

        Tip: Use `perch` for full onboarding (`perch connect`, `perch doctor`, `perch status`, `perch demo`).

        """
        FileHandle.standardOutput.write(Data(help.utf8))
        exit(EXIT_SUCCESS)
    case "-V", "--version":
        FileHandle.standardOutput.write(Data("perch-discover \(PerchCLI.version)\n".utf8))
        exit(EXIT_SUCCESS)
    case "--json":
        forceJSON = true
        i += 1
    case "--human":
        forceHuman = true
        i += 1
    case "--explain", "--verbose", "-v":
        explain = true
        i += 1
    case "--no-color":
        noColor = true
        i += 1
    case "--watch", "-w":
        watchArgs.append("--watch")
        if i + 1 < rawArgs.count, let val = Double(rawArgs[i + 1]), val > 0 {
            watchArgs.append(rawArgs[i + 1])
            i += 2
        } else {
            i += 1
        }
    case "--iterations", "--interval":
        guard i + 1 < rawArgs.count else {
            FileHandle.standardError.write(Data("perch-discover: missing value for '\(arg)'.\n".utf8))
            exit(2)
        }
        watchArgs.append(arg)
        watchArgs.append(rawArgs[i + 1])
        i += 2
    default:
        let msg = "perch-discover: unknown argument '\(arg)'. Run `perch-discover --help` for usage.\n"
        FileHandle.standardError.write(Data(msg.utf8))
        exit(2)
    }
}

if forceJSON && forceHuman {
    FileHandle.standardError.write(Data("perch-discover: cannot pass both --json and --human.\n".utf8))
    exit(2)
}

var forwarded = ["discover"]
let emitJSON = forceJSON || (!forceHuman && !stdoutIsTTY)
if emitJSON { forwarded.append("--json") }
if explain { forwarded.append("--explain") }
if noColor { forwarded.append("--no-color") }
forwarded.append(contentsOf: watchArgs)

let cli = PerchCLI(isStdoutTTY: stdoutIsTTY)
let result = await cli.run(arguments: forwarded) { chunk in
    FileHandle.standardOutput.write(Data(chunk.utf8))
}
if !result.stdout.isEmpty {
    FileHandle.standardOutput.write(Data(result.stdout.utf8))
}
if !result.stderr.isEmpty {
    FileHandle.standardError.write(Data(result.stderr.utf8))
}
exit(result.exitCode)
