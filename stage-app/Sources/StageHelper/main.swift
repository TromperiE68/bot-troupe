import Darwin
import Foundation
import OrcaPetStageCore

// Prevent SIGPIPE from terminating the helper if the host closes stdout early.
signal(SIGPIPE, SIG_IGN)

private func writeAll(_ text: String, to fd: Int32) {
    let bytes = Array(text.utf8)
    bytes.withUnsafeBufferPointer { buffer in
        guard let base = buffer.baseAddress else { return }
        var offset = 0
        while offset < buffer.count {
            let written = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
            if written > 0 {
                offset += written
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())

// Built-in zero-dependency MCP stdio server (`StageHelper mcp`).
if arguments.first == "mcp" {
    if arguments.contains("-h") || arguments.contains("--help") {
        writeAll(AgentSayParser.usageText, to: STDOUT_FILENO)
        Darwin.exit(0)
    }
    let code = StageMcpStdio.run(environment: ProcessInfo.processInfo.environment)
    Darwin.exit(code)
}

let result = StageHelperRuntime.run(
    arguments: arguments,
    environment: ProcessInfo.processInfo.environment,
    readStdin: { policy in
        HookStdinReader.readStandardInput(policy: policy)
    },
    dispatcher: LoopbackHookDispatcher()
)

if let stdout = result.stdout, !stdout.isEmpty {
    writeAll(stdout, to: STDOUT_FILENO)
}
if let stderr = result.stderr, !stderr.isEmpty {
    writeAll(stderr, to: STDERR_FILENO)
}
Darwin.exit(result.exitCode)
