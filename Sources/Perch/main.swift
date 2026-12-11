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
let cli = PerchCLI(isStdoutTTY: stdoutIsTTY)
let result = await cli.run(
    arguments: args,
    stdinData: nil,
    streamWriter: { chunk in
        FileHandle.standardOutput.write(Data(chunk.utf8))
    },
    stdinProvider: { stdinIsTTY ? nil : FileHandle.standardInput.readDataToEndOfFile() }
)

if !result.stdout.isEmpty {
    FileHandle.standardOutput.write(Data(result.stdout.utf8))
}
if !result.stderr.isEmpty {
    FileHandle.standardError.write(Data(result.stderr.utf8))
}
exit(result.exitCode)
