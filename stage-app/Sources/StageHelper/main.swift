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

let result = StageHelperRuntime.run(
    arguments: Array(CommandLine.arguments.dropFirst()),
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
