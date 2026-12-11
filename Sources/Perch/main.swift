import Foundation
import PerchCLI

#if canImport(Darwin)
import Darwin
#elseif os(Linux)
import Glibc
#endif

let stdoutIsTTY = isatty(STDOUT_FILENO) != 0
let stdinIsTTY = isatty(STDIN_FILENO) != 0

let args = Array(CommandLine.arguments.dropFirst())
let stdinData: Data?
if args.first == "hook" && !stdinIsTTY {
    stdinData = FileHandle.standardInput.readDataToEndOfFile()
} else {
    stdinData = nil
}

let cli = PerchCLI(isStdoutTTY: stdoutIsTTY)
let result = await cli.run(arguments: args, stdinData: stdinData) { chunk in
    FileHandle.standardOutput.write(Data(chunk.utf8))
}

if !result.stdout.isEmpty {
    FileHandle.standardOutput.write(Data(result.stdout.utf8))
}
if !result.stderr.isEmpty {
    FileHandle.standardError.write(Data(result.stderr.utf8))
}
exit(result.exitCode)
