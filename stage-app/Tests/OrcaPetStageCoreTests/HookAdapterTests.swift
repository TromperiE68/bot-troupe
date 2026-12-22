import Darwin
import Foundation
import Testing
@testable import OrcaPetStageCore

private final class RecordingHookDispatcher: HookEventDispatching, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(command: StageHelperCommand, context: HookDispatchContext)] = []
    private let outcome: HookDispatchOutcome

    init(outcome: HookDispatchOutcome = .delivered) {
        self.outcome = outcome
    }

    var calls: [(command: StageHelperCommand, context: HookDispatchContext)] {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    func dispatch(command: StageHelperCommand, context: HookDispatchContext) -> HookDispatchOutcome {
        lock.lock()
        _calls.append((command, context))
        lock.unlock()
        return outcome
    }
}

private final class RecordingHTTPClient: HookHTTPPosting, @unchecked Sendable {
    struct Call: Sendable {
        let endpoint: String
        let body: Data
        let bearerToken: String
        let policy: HookTransportPolicy
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private let result: HookHTTPResult

    init(result: HookHTTPResult = .delivered(statusCode: 200)) {
        self.result = result
    }

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    func post(endpoint: String, body: Data, bearerToken: String, policy: HookTransportPolicy) -> HookHTTPResult {
        lock.lock()
        _calls.append(Call(endpoint: endpoint, body: body, bearerToken: bearerToken, policy: policy))
        lock.unlock()
        return result
    }
}

private struct FakeProcessProvider: HookProcessProviding {
    let startPID: Int32
    let records: [Int32: HookProcessRecord]
    let bundleIds: [String: String]

    func currentParentPID() -> Int32 { startPID }
    func processRecord(for pid: Int32) -> HookProcessRecord? { records[pid] }
    func bundleIdentifier(forAppURL appURL: URL) -> String? { bundleIds[appURL.path] }
}

private final class EphemeralLoopbackServer {
    let port: UInt16
    private let listenFD: Int32
    private let statusLine: String
    private let lock = NSLock()
    private var _receivedRaw: Data = Data()
    private var _listenClosed = false
    private let doneCondition = NSCondition()
    private var _isDone = false
    private var _hasStarted = false

    var receivedRaw: Data {
        lock.lock()
        defer { lock.unlock() }
        return _receivedRaw
    }

    init(statusLine: String = "HTTP/1.1 200 OK") throws {
        self.statusLine = statusLine
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        try #require(fd >= 0)
        self.listenFD = fd

        var reuse: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.stride))
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.stride))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.stride)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.stride))
            }
        }
        if bindRC != 0 {
            Darwin.close(fd)
            throw NSError(domain: "EphemeralLoopbackServer", code: Int(errno))
        }
        guard Darwin.listen(fd, 1) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "EphemeralLoopbackServer", code: Int(errno))
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.stride)
        let nameRC = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &len)
            }
        }
        guard nameRC == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "EphemeralLoopbackServer", code: Int(errno))
        }
        self.port = UInt16(bigEndian: bound.sin_port)

        // Use a dedicated thread (like ManagedPipeWriter) so heavy parallel Swift Testing
        // workloads on low-core runners cannot starve libdispatch's global queue before accept().
        let thread = Thread { [weak self] in
            self?.acceptOnce()
        }
        thread.name = "orca-pet-stage.test.loopback-server"
        thread.qualityOfService = .userInitiated
        thread.start()
        let startDeadline = Date(timeIntervalSinceNow: 2.0)
        doneCondition.lock()
        while !_hasStarted && doneCondition.wait(until: startDeadline) {}
        doneCondition.unlock()
    }

    private func markStarted() {
        doneCondition.lock()
        _hasStarted = true
        doneCondition.broadcast()
        doneCondition.unlock()
    }

    private func markDone() {
        doneCondition.lock()
        _isDone = true
        doneCondition.broadcast()
        doneCondition.unlock()
    }

    private func closeListenSocket() {
        lock.lock()
        let shouldClose = !_listenClosed
        _listenClosed = true
        lock.unlock()
        if shouldClose {
            _ = Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
        }
    }

    private func acceptOnce() {
        markStarted()
        defer { markDone() }
        var clientAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.stride)
        let client = withUnsafeMutablePointer(to: &clientAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.accept(listenFD, sa, &len)
            }
        }
        guard client >= 0 else { return }
        defer { Darwin.close(client) }
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.stride))

        var buf = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.recv(client, &buf, buf.count, 0)
        if n > 0 {
            lock.lock()
            _receivedRaw = Data(buf[0..<n])
            lock.unlock()
        }
        let resp = "\(statusLine)\r\nLocation: http://127.0.0.1:1/never\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
        resp.withCString { ptr in
            _ = Darwin.send(client, ptr, strlen(ptr), 0)
        }
    }

    /// Idempotent bounded wait: returns `true` once the accept thread has exited, `false` on timeout.
    @discardableResult
    func wait(timeoutSec: TimeInterval = 2.0) -> Bool {
        let deadline = Date(timeIntervalSinceNow: max(0.0, timeoutSec))
        doneCondition.lock()
        defer { doneCondition.unlock() }
        while !_isDone {
            if !doneCondition.wait(until: deadline) {
                return _isDone
            }
        }
        return true
    }

    deinit {
        closeListenSocket()
        doneCondition.lock()
        let needWait = _hasStarted && !_isDone
        doneCondition.unlock()
        if needWait {
            _ = wait(timeoutSec: 1.0)
        }
    }
}

private enum PipeWriteOutcome: Equatable, Sendable {
    case completed(bytesWritten: Int)
    case brokenPipe(bytesWritten: Int)
    case cancelled(bytesWritten: Int)
    case failed(errnoCode: Int32, bytesWritten: Int)
}

/// Owns a test POSIX pipe with per-descriptor `F_SETNOSIGPIPE` (never modifies global `SIGPIPE`)
/// and synchronized single-close lifetime for both ends.
private final class ManagedTestPipe: @unchecked Sendable {
    private let lock = NSLock()
    private var _readFD: Int32
    private var _writeFD: Int32

    var readFD: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return _readFD
    }

    init() throws {
        var fds: [Int32] = [-1, -1]
        try #require(Darwin.pipe(&fds) == 0)
        let rc = Darwin.fcntl(fds[1], F_SETNOSIGPIPE, 1)
        if rc != 0 {
            let err = errno
            Darwin.close(fds[0])
            Darwin.close(fds[1])
            throw NSError(domain: "ManagedTestPipe", code: Int(err))
        }
        self._readFD = fds[0]
        self._writeFD = fds[1]
    }

    func takeWriteFD() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        let fd = _writeFD
        _writeFD = -1
        return fd
    }

    func closeReadEnd() {
        lock.lock()
        let fd = _readFD
        _readFD = -1
        lock.unlock()
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    func closeWriteEnd() {
        lock.lock()
        let fd = _writeFD
        _writeFD = -1
        lock.unlock()
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    deinit {
        closeReadEnd()
        closeWriteEnd()
    }
}

private final class ManagedPipeWriter: @unchecked Sendable {
    private let pipe: ManagedTestPipe
    private let stateCondition = NSCondition()
    private var _hasStarted = false
    private var _hasFinished = false
    private var _writeFDClosed = false
    private var _cancelled = false
    private var _outcome: PipeWriteOutcome = .cancelled(bytesWritten: 0)

    var didStart: Bool {
        stateCondition.lock()
        defer { stateCondition.unlock() }
        return _hasStarted
    }

    var didFinish: Bool {
        stateCondition.lock()
        defer { stateCondition.unlock() }
        return _hasFinished
    }

    var isWriteFDClosed: Bool {
        stateCondition.lock()
        defer { stateCondition.unlock() }
        return _writeFDClosed
    }

    private var isCancelled: Bool {
        stateCondition.lock()
        defer { stateCondition.unlock() }
        return _cancelled
    }

    init(
        pipe: ManagedTestPipe,
        chunks: [Data],
        interChunkDelayMs: Int = 0,
        closeWriteEndWhenDone: Bool = true
    ) {
        self.pipe = pipe
        let fd = pipe.takeWriteFD()
        let thread = Thread { [self] in
            defer {
                if closeWriteEndWhenDone && fd >= 0 {
                    Darwin.close(fd)
                }
                self.stateCondition.lock()
                if closeWriteEndWhenDone || fd < 0 {
                    self._writeFDClosed = true
                }
                self._hasFinished = true
                self.stateCondition.broadcast()
                self.stateCondition.unlock()
            }
            self.stateCondition.lock()
            self._hasStarted = true
            self.stateCondition.broadcast()
            self.stateCondition.unlock()
            guard fd >= 0 else {
                self.setOutcome(.failed(errnoCode: EBADF, bytesWritten: 0))
                return
            }

            var totalWritten = 0
            for (idx, chunk) in chunks.enumerated() {
                if idx > 0 && interChunkDelayMs > 0 {
                    if self.waitUnlessCancelled(delayMs: interChunkDelayMs) {
                        self.setOutcome(.cancelled(bytesWritten: totalWritten))
                        return
                    }
                }
                if self.isCancelled {
                    self.setOutcome(.cancelled(bytesWritten: totalWritten))
                    return
                }
                let status = Self.writeChunk(chunk, to: fd, cancelCheck: { self.isCancelled })
                switch status {
                case .completed(let n):
                    totalWritten += n
                case .brokenPipe(let n):
                    self.setOutcome(.brokenPipe(bytesWritten: totalWritten + n))
                    return
                case .cancelled(let n):
                    self.setOutcome(.cancelled(bytesWritten: totalWritten + n))
                    return
                case .failed(let code, let n):
                    self.setOutcome(.failed(errnoCode: code, bytesWritten: totalWritten + n))
                    return
                }
            }
            self.setOutcome(.completed(bytesWritten: totalWritten))
        }
        thread.qualityOfService = .userInteractive
        thread.name = "HookAdapterTests.ManagedPipeWriter"
        thread.start()

        let startDeadline = Date(timeIntervalSinceNow: 2.0)
        stateCondition.lock()
        while !_hasStarted {
            if !stateCondition.wait(until: startDeadline) {
                break
            }
        }
        stateCondition.unlock()
    }

    private func waitUnlessCancelled(delayMs: Int) -> Bool {
        let deadline = Date(timeIntervalSinceNow: Double(delayMs) / 1_000.0)
        stateCondition.lock()
        defer { stateCondition.unlock() }
        while !_cancelled {
            if !stateCondition.wait(until: deadline) {
                return _cancelled
            }
        }
        return true
    }

    private func setOutcome(_ outcome: PipeWriteOutcome) {
        stateCondition.lock()
        _outcome = outcome
        stateCondition.unlock()
    }

    /// Idempotently cancels the writer, closes the read end to unblock any full-pipe write via `EPIPE`,
    /// and waits up to `timeoutSec` for actual thread completion. Returns `nil` on timeout.
    func cancelAndJoinAfterClosingRead(timeoutSec: TimeInterval = 2.0) -> PipeWriteOutcome? {
        stateCondition.lock()
        _cancelled = true
        let alreadyFinished = _hasFinished
        let existingOutcome = _outcome
        stateCondition.broadcast()
        stateCondition.unlock()
        pipe.closeReadEnd()
        if alreadyFinished {
            return existingOutcome
        }
        return waitForCompletion(timeoutSec: timeoutSec)
    }

    /// Idempotent bounded wait for actual writer completion (including descriptor close).
    /// Returns `nil` if the writer has not finished before `timeoutSec`.
    func waitForCompletion(timeoutSec: TimeInterval = 2.0) -> PipeWriteOutcome? {
        let deadline = Date(timeIntervalSinceNow: max(0.0, timeoutSec))
        stateCondition.lock()
        defer { stateCondition.unlock() }
        while !_hasFinished {
            if !stateCondition.wait(until: deadline) {
                return _hasFinished ? _outcome : nil
            }
        }
        return _outcome
    }

    private static func writeChunk(_ data: Data, to fd: Int32, cancelCheck: () -> Bool) -> PipeWriteOutcome {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return .completed(bytesWritten: 0) }
            var offset = 0
            while offset < raw.count {
                if cancelCheck() {
                    return .cancelled(bytesWritten: offset)
                }
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else if n < 0 && errno == EPIPE {
                    return .brokenPipe(bytesWritten: offset)
                } else {
                    return .failed(errnoCode: errno, bytesWritten: offset)
                }
            }
            return .completed(bytesWritten: offset)
        }
    }
}

@Suite("HookAdapter Foundation & v2 Transport Tests")
struct HookAdapterTests {
    private func writeBytes(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stage-helper-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))], ofItemAtPath: dir.path)
        return dir
    }

    private func writePrivateToken(_ token: String, in dir: URL, mode: Int16 = 0o600, name: String = "auth.token") throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data((token + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: url.path)
        return url
    }

    // MARK: - Protocol Alignment & Tool Mode Contracts

    @Test("All 7 hook modes align 1-to-1 with HarnessID.integrationKey and StageProtocol constants")
    func toolModeAndProtocolAlignment() {
        #expect(HookToolMode.allCases.count == 7)
        for mode in HookToolMode.allCases {
            #expect(HookToolMode(cliFlag: mode.cliFlag) == mode)
            #expect(mode.harnessID.integrationKey == mode.rawValue)
            #expect(mode.alwaysFailsOpen)
        }

        #expect(HookLimits.maxDisplayNameLength == StageProtocol.maxDisplayNameLength)
        #expect(HookLimits.maxDisplayNameLength == 48)
        #expect(HookLimits.defaultPort == StageProtocol.defaultPort)
        #expect(HookLimits.maxStdinBytes == StageProtocol.maxPayloadBytes)
        #expect(HookLimits.maxEventIdLength == StageProtocol.maxEventIdLength)
        #expect(HookLimits.maxIdentifierLength == StageProtocol.maxIdentifierLength)
        #expect(HookLimits.maxBasenameLength == StageProtocol.maxBasenameLength)
        #expect(HookLimits.maxBundleIdLength == StageProtocol.maxBundleIdLength)

        #expect(HookHarnessResolver.resolve(raw: "claude") == .claudeCode)
        #expect(HookHarnessResolver.resolve(raw: "claude_code") == .claudeCode)
        #expect(HookHarnessResolver.resolve(raw: "gemini") == .geminiCLI)
        #expect(HookHarnessResolver.resolve(raw: "dsh") == .deepseekHarness)
        #expect(HookHarnessResolver.resolve(raw: "deepseek_harness") == .deepseekHarness)
        #expect(HookHarnessResolver.resolve(raw: "orca-plugin") == .orca)
        #expect(HookHarnessResolver.resolve(raw: "custom-agent") == .external)

        #expect(HookToolMode.antigravity.stdoutJSON(argvEvent: "PreInvocation") == "{}")
        #expect(HookToolMode.gemini.stdoutJSON(argvEvent: "BeforeTool") == "{}")
        #expect(HookToolMode.cursor.stdoutJSON(argvEvent: "beforeSubmitPrompt") == #"{"continue": true}"#)
        #expect(HookToolMode.cursor.stdoutJSON(argvEvent: nil, stdinEvent: "Before-Submit-Prompt") == #"{"continue": true}"#)
        #expect(HookToolMode.cursor.stdoutJSON(argvEvent: "stop", stdinEvent: "beforeSubmitPrompt") == "{}")
        #expect(HookToolMode.claude.stdoutJSON(argvEvent: "Stop") == nil)
        #expect(HookToolMode.codex.stdoutJSON(argvEvent: "Stop") == nil)
        #expect(HookToolMode.dsh.stdoutJSON(argvEvent: "Stop") == nil)
        #expect(HookToolMode.opencode.stdoutJSON(argvEvent: "session.idle") == nil)
    }

    // MARK: - Sanitization, Basename, Identifiers & Bundles

    @Test("Sanitizer enforces basename, exact 128-char ID boundary, displayName=48, and reverse-DNS bundles")
    func sanitizerRules() {
        #expect(HookTextSanitizer.extractBasename(fromPath: "/tmp/org/my-repo///") == "my-repo")
        #expect(HookTextSanitizer.extractBasename(fromPath: "/Users/exampleuser") == nil)
        #expect(HookTextSanitizer.extractBasename(fromPath: "///Users/exampleuser/") == nil)
        #expect(HookTextSanitizer.extractBasename(fromPath: "/home/dev") == nil)
        #expect(HookTextSanitizer.extractBasename(fromPath: "/tmp/custom-home", currentHome: "/tmp/custom-home") == nil)
        #expect(HookTextSanitizer.extractBasename(fromPath: ".") == nil)
        #expect(HookTextSanitizer.extractBasename(fromPath: "..") == nil)
        #expect(HookTextSanitizer.extractBasename(fromPath: "~") == nil)
        #expect(HookTextSanitizer.extractBasename(fromPath: "/tmp/a\nb") == nil)
        let longDir = HookTextSanitizer.extractBasename(fromPath: "/tmp/" + String(repeating: "d", count: 90))
        #expect(longDir?.count == StageProtocol.maxBasenameLength)

        let id128 = String(repeating: "a", count: 128)
        let id129 = String(repeating: "a", count: 129)
        #expect(HookTextSanitizer.sanitizeIdentifier(id128) == id128)
        #expect(HookTextSanitizer.sanitizeIdentifier(id129) == nil)
        #expect(HookTextSanitizer.sanitizeIdentifier("bad/id") == nil)
        #expect(HookTextSanitizer.sanitizeIdentifier("bad id") == nil)

        let longDisplay = HookTextSanitizer.sanitizeDisplayName(String(repeating: "L", count: 80))
        #expect(longDisplay?.count == 48)

        #expect(HookTextSanitizer.validateBundleIdentifier("com.mitchellh.ghostty") == "com.mitchellh.ghostty")
        #expect(HookTextSanitizer.validateBundleIdentifier("codex") == nil)
        #expect(HookTextSanitizer.validateBundleIdentifier("claude-code") == nil)
        #expect(HookTextSanitizer.validateBundleIdentifier("/Applications/Ghostty.app") == nil)
        #expect(HookTextSanitizer.validateBundleIdentifier("com.bad bundle.id") == nil)
    }

    // MARK: - Host Metadata Resolver

    @Test("Host resolver climbs past Electron helpers, rejects SSH/tmux ambiguity, and never falls back to Orca")
    func hostMetadataGuards() {
        let electronTree = FakeProcessProvider(
            startPID: 500,
            records: [
                500: HookProcessRecord(pid: 500, parentPid: 400, executablePath: "/bin/zsh", startedAtMs: 1_700_000_000_500),
                400: HookProcessRecord(
                    pid: 400,
                    parentPid: 300,
                    executablePath: "/Applications/Cursor.app/Contents/Frameworks/Cursor Helper (Plugin).app/Contents/MacOS/Cursor Helper (Plugin)",
                    startedAtMs: 1_700_000_000_400
                ),
                300: HookProcessRecord(
                    pid: 300,
                    parentPid: 1,
                    executablePath: "/Applications/Cursor.app/Contents/MacOS/Cursor",
                    startedAtMs: 1_700_000_000_300
                )
            ],
            bundleIds: [
                "/Applications/Cursor.app": "com.todesktop.230313mzl4w4u92"
            ]
        )
        let cursorHost = HookHostMetadataResolver.resolve(environment: [:], processProvider: electronTree)
        #expect(cursorHost?.bundleId == "com.todesktop.230313mzl4w4u92")
        #expect(cursorHost?.pid == 300)
        #expect(cursorHost?.startedAtMs == 1_700_000_000_300)
        #expect(cursorHost?.confidence == .exactPID)

        // SSH suppresses both ancestor walk and env hints
        #expect(
            HookHostMetadataResolver.resolve(
                environment: ["SSH_CONNECTION": "10.0.0.1 1000 10.0.0.2 22", "__CFBundleIdentifier": "com.apple.Terminal"],
                processProvider: electronTree
            ) == nil
        )

        // Terminal.app under /System/Applications/Utilities/ is accepted; /System/Library/ is skipped
        let terminalTree = FakeProcessProvider(
            startPID: 210,
            records: [
                210: HookProcessRecord(pid: 210, parentPid: 200, executablePath: "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow", startedAtMs: 1000),
                200: HookProcessRecord(pid: 200, parentPid: 1, executablePath: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal", startedAtMs: 2000)
            ],
            bundleIds: [
                "/System/Applications/Utilities/Terminal.app": "com.apple.Terminal",
                "/System/Library/CoreServices/loginwindow.app": "com.apple.loginwindow"
            ]
        )
        let termHost = HookHostMetadataResolver.resolve(environment: [:], processProvider: terminalTree)
        #expect(termHost?.bundleId == "com.apple.Terminal")
        #expect(termHost?.pid == 200)
        #expect(termHost?.confidence == .exactPID)

        // Detached / no GUI ancestor
        let detached = FakeProcessProvider(startPID: 1, records: [:], bundleIds: [:])

        // TMUX suppresses stale __CFBundleIdentifier / TERM_PROGRAM
        #expect(
            HookHostMetadataResolver.resolve(
                environment: ["TMUX": "/tmp/tmux-501/default,123,0", "__CFBundleIdentifier": "com.mitchellh.ghostty", "TERM_PROGRAM": "ghostty"],
                processProvider: detached
            ) == nil
        )

        // Safe allowlisted __CFBundleIdentifier -> terminalHint without fake PID/start time
        let envHost = HookHostMetadataResolver.resolve(
            environment: ["__CFBundleIdentifier": "com.mitchellh.ghostty"],
            processProvider: detached
        )
        #expect(envHost?.bundleId == "com.mitchellh.ghostty")
        #expect(envHost?.pid == nil)
        #expect(envHost?.startedAtMs == nil)
        #expect(envHost?.confidence == .terminalHint)

        // Cursor TERM_PROGRAM=vscode collision guarded
        #expect(
            HookHostMetadataResolver.resolve(
                environment: ["TERM_PROGRAM": "vscode", "CURSOR_TRACE_ID": "abc123"],
                processProvider: detached
            ) == nil
        )

        // Harness slug rejected and never falls back to Orca
        #expect(
            HookHostMetadataResolver.resolve(
                overrideBundle: "codex",
                environment: ["__CFBundleIdentifier": "codex"],
                processProvider: detached
            ) == nil
        )

        // Cycle guard terminates cleanly
        let cyclic = FakeProcessProvider(
            startPID: 10,
            records: [
                10: HookProcessRecord(pid: 10, parentPid: 11, executablePath: "/usr/bin/env"),
                11: HookProcessRecord(pid: 11, parentPid: 10, executablePath: "/usr/bin/env")
            ],
            bundleIds: [:]
        )
        #expect(HookHostMetadataResolver.resolve(environment: [:], processProvider: cyclic) == nil)
    }

    @Test("Incomplete or conflicting host PID/start metadata drops all host fields without env re-inference")
    func pairedHostMetadataEndToEndSerializationRegression() throws {
        let terminalExec = "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"
        let terminalBundles = ["/System/Applications/Utilities/Terminal.app": "com.apple.Terminal"]
        let terminalEnv = [
            "__CFBundleIdentifier": "com.apple.Terminal",
            "TERM_PROGRAM": "Apple_Terminal"
        ]
        let hookInv = HookInvocation(mode: .claude)
        let hookRaw = Data(#"{"hook_event_name":"UserPromptSubmit","session_id":"s-host-check"}"#.utf8)

        func encodeThroughPipeline(
            overrideBundle: String? = nil,
            env: [String: String],
            provider: HookProcessProviding
        ) throws -> (resolved: HookHostMetadata?, event: Event, json: [String: Any]) {
            let resolved = HookHostMetadataResolver.resolve(
                overrideBundle: overrideBundle,
                environment: env,
                processProvider: provider
            )
            let event = try #require(HookEventNormalizer.normalizeHook(
                invocation: hookInv,
                rawJSON: hookRaw,
                hostMetadata: resolved,
                nowMs: 1_766_179_010_000
            ))
            let data = try #require(HookEventNormalizer.encodeEvent(event))
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return (resolved, event, json)
        }

        // 1. Exact reported bug: Terminal ancestor PID 42 with startedAtMs=nil (even with matching env hints & overrideBundle)
        let missingStartTree = FakeProcessProvider(
            startPID: 42,
            records: [
                42: HookProcessRecord(pid: 42, parentPid: 1, executablePath: terminalExec, startedAtMs: nil)
            ],
            bundleIds: terminalBundles
        )
        let missingStart = try encodeThroughPipeline(env: terminalEnv, provider: missingStartTree)
        #expect(missingStart.resolved == nil)
        #expect(missingStart.event.hostBinding == .unbound)
        #expect(missingStart.json["host_bundle"] == nil)
        #expect(missingStart.json["host_pid"] == nil)
        #expect(missingStart.json["host_started_at"] == nil)

        // Also reject explicit overrideBundle when enclosing GUI ancestor itself is unreliable.
        let overrideWithUnreliable = try encodeThroughPipeline(
            overrideBundle: "com.apple.Terminal",
            env: terminalEnv,
            provider: missingStartTree
        )
        #expect(overrideWithUnreliable.resolved == nil)
        #expect(overrideWithUnreliable.json["host_bundle"] == nil)
        #expect(overrideWithUnreliable.json["host_pid"] == nil)
        #expect(overrideWithUnreliable.json["host_started_at"] == nil)

        // 2. Out-of-range/zero/negative start time, PID conflict, and missing Info.plist bundle ID all drop host metadata
        let badStartValues: [Int64?] = [0, -100, Int64.max]
        for badStart in badStartValues {
            let tree = FakeProcessProvider(
                startPID: 42,
                records: [42: HookProcessRecord(pid: 42, parentPid: 1, executablePath: terminalExec, startedAtMs: badStart)],
                bundleIds: terminalBundles
            )
            let out = try encodeThroughPipeline(env: terminalEnv, provider: tree)
            #expect(out.resolved == nil)
            #expect(out.json["host_bundle"] == nil)
            #expect(out.json["host_pid"] == nil)
            #expect(out.json["host_started_at"] == nil)
        }

        let conflictingPIDTree = FakeProcessProvider(
            startPID: 42,
            records: [42: HookProcessRecord(pid: 99, parentPid: 1, executablePath: terminalExec, startedAtMs: 1_766_178_000_000)],
            bundleIds: terminalBundles
        )
        let conflictOut = try encodeThroughPipeline(env: terminalEnv, provider: conflictingPIDTree)
        #expect(conflictOut.resolved == nil)
        #expect(conflictOut.json["host_bundle"] == nil)
        #expect(conflictOut.json["host_pid"] == nil)
        #expect(conflictOut.json["host_started_at"] == nil)

        let missingPlistTree = FakeProcessProvider(
            startPID: 42,
            records: [42: HookProcessRecord(pid: 42, parentPid: 1, executablePath: terminalExec, startedAtMs: 1_766_178_000_000)],
            bundleIds: [:]
        )
        let missingPlistOut = try encodeThroughPipeline(env: terminalEnv, provider: missingPlistTree)
        #expect(missingPlistOut.resolved == nil)
        #expect(missingPlistOut.json["host_bundle"] == nil)
        #expect(missingPlistOut.json["host_pid"] == nil)
        #expect(missingPlistOut.json["host_started_at"] == nil)

        // 3. Bidirectional missing halves through direct HookHostMetadata -> normalizeHook/normalizeLegacyEvent -> encodeEvent
        let partialMetadatas: [HookHostMetadata] = [
            HookHostMetadata(bundleId: "com.apple.Terminal", pid: 42, startedAtMs: nil, confidence: .exactPID),
            HookHostMetadata(bundleId: "com.apple.Terminal", pid: 42, startedAtMs: nil, confidence: .bundleOnly),
            HookHostMetadata(bundleId: "com.apple.Terminal", pid: 42, startedAtMs: nil, confidence: .terminalHint),
            HookHostMetadata(bundleId: "com.apple.Terminal", pid: nil, startedAtMs: 1_766_178_000_000, confidence: .exactPID),
            HookHostMetadata(bundleId: "com.apple.Terminal", pid: nil, startedAtMs: 1_766_178_000_000, confidence: .bundleOnly),
            HookHostMetadata(bundleId: "com.apple.Terminal", pid: nil, startedAtMs: 1_766_178_000_000, confidence: .terminalHint),
            HookHostMetadata(bundleId: "com.apple.Terminal", pid: 0, startedAtMs: 1_766_178_000_000, confidence: .exactPID),
            HookHostMetadata(bundleId: "com.apple.Terminal", pid: 42, startedAtMs: 0, confidence: .exactPID),
            HookHostMetadata(bundleId: "com.apple.Terminal", pid: nil, startedAtMs: nil, confidence: .exactPID)
        ]
        let legacyArgs = LegacyEventArgs(bot: "claude", state: .working)
        for meta in partialMetadatas {
            let hookEv = try #require(HookEventNormalizer.normalizeHook(invocation: hookInv, rawJSON: hookRaw, hostMetadata: meta, nowMs: 1_766_179_010_000))
            let hookData = try #require(HookEventNormalizer.encodeEvent(hookEv))
            let hookJSON = try #require(JSONSerialization.jsonObject(with: hookData) as? [String: Any])
            #expect(hookJSON["host_bundle"] == nil)
            #expect(hookJSON["host_pid"] == nil)
            #expect(hookJSON["host_started_at"] == nil)

            let legacyEv = try #require(HookEventNormalizer.normalizeLegacyEvent(args: legacyArgs, hostMetadata: meta, nowMs: 1_766_179_010_000))
            let legacyData = try #require(HookEventNormalizer.encodeEvent(legacyEv))
            let legacyJSON = try #require(JSONSerialization.jsonObject(with: legacyData) as? [String: Any])
            #expect(legacyJSON["host_bundle"] == nil)
            #expect(legacyJSON["host_pid"] == nil)
            #expect(legacyJSON["host_started_at"] == nil)
        }

        // 4. Direct Event serialization rejects partial PID/start or missing bundle
        let directPartials: [Event] = [
            Event(source: .hook, harness: .claudeCode, eventId: "e-p1", occurredAtMs: 1_766_179_010_000, state: .working, hostBundle: "com.apple.Terminal", hostPid: 42, hostStartedAt: nil),
            Event(source: .hook, harness: .claudeCode, eventId: "e-p2", occurredAtMs: 1_766_179_010_000, state: .working, hostBundle: "com.apple.Terminal", hostPid: nil, hostStartedAt: 1_766_178_000_000),
            Event(source: .hook, harness: .claudeCode, eventId: "e-p3", occurredAtMs: 1_766_179_010_000, state: .working, hostBundle: nil, hostPid: 42, hostStartedAt: 1_766_178_000_000)
        ]
        for partialEvent in directPartials {
            let encoded = try #require(HookEventNormalizer.encodeEvent(partialEvent))
            let dict = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            #expect(dict["host_bundle"] == nil)
            #expect(dict["host_pid"] == nil)
            #expect(dict["host_started_at"] == nil)
        }

        // 5. Legal control A: complete valid Terminal ancestor emits paired host_pid + host_started_at + host_bundle
        let validTree = FakeProcessProvider(
            startPID: 42,
            records: [
                42: HookProcessRecord(pid: 42, parentPid: 1, executablePath: terminalExec, startedAtMs: 1_766_178_000_000)
            ],
            bundleIds: terminalBundles
        )
        let validOut = try encodeThroughPipeline(env: terminalEnv, provider: validTree)
        #expect(validOut.resolved?.confidence == .exactPID)
        #expect(validOut.event.hostBinding.confidence == .exactPID)
        #expect(validOut.json["host_bundle"] as? String == "com.apple.Terminal")
        #expect(validOut.json["host_pid"] as? Int == 42)
        #expect(validOut.json["host_started_at"] as? Int64 == 1_766_178_000_000)

        // 6. Legal control B: independent trusted env mapping emits host_bundle only (no PID/start)
        let detached = FakeProcessProvider(startPID: 1, records: [:], bundleIds: [:])
        let envCF = try encodeThroughPipeline(env: ["__CFBundleIdentifier": "com.mitchellh.ghostty"], provider: detached)
        #expect(envCF.resolved?.confidence == .terminalHint)
        #expect(envCF.json["host_bundle"] as? String == "com.mitchellh.ghostty")
        #expect(envCF.json["host_pid"] == nil)
        #expect(envCF.json["host_started_at"] == nil)

        let envTerm = try encodeThroughPipeline(env: ["TERM_PROGRAM": "Apple_Terminal"], provider: detached)
        #expect(envTerm.resolved?.confidence == .terminalHint)
        #expect(envTerm.json["host_bundle"] as? String == "com.apple.Terminal")
        #expect(envTerm.json["host_pid"] == nil)
        #expect(envTerm.json["host_started_at"] == nil)

        // 7. Existing SSH & tmux rejections preserved through full serialization
        let sshOut = try encodeThroughPipeline(
            env: ["SSH_CONNECTION": "10.0.0.1 1234 10.0.0.2 22", "__CFBundleIdentifier": "com.apple.Terminal"],
            provider: validTree
        )
        #expect(sshOut.resolved == nil)
        #expect(sshOut.json["host_bundle"] == nil)
        #expect(sshOut.json["host_pid"] == nil)
        #expect(sshOut.json["host_started_at"] == nil)

        let tmuxOut = try encodeThroughPipeline(
            env: ["TMUX": "/tmp/tmux-501/default,1,0", "__CFBundleIdentifier": "com.mitchellh.ghostty", "TERM_PROGRAM": "ghostty"],
            provider: detached
        )
        #expect(tmuxOut.resolved == nil)
        #expect(tmuxOut.json["host_bundle"] == nil)
        #expect(tmuxOut.json["host_pid"] == nil)
        #expect(tmuxOut.json["host_started_at"] == nil)
    }

    // MARK: - v2 Event Normalization (All 7 Tools, Zero Forbidden Fields)

    @Test("Normalizer produces strict v2 events, preserves upstream metadata, and omits forbidden fields")
    func v2NormalizationAcrossSevenTools() throws {
        let host = HookHostMetadata(bundleId: "com.mitchellh.ghostty", pid: 4210, startedAtMs: 1_766_178_000_000, confidence: .exactPID)

        // Claude PreToolUse + connection_id + cwd basename + message dropped
        let claudeInv = HookInvocation(
            mode: .claude,
            overrides: HookOverrides(connectionId: "conn-gen-1")
        )
        let claudeRaw = Data(#"{"hook_event_name":"PreToolUse","event_id":"ev-1","session_id":"s1","turn_id":"t1","tool_name":"Edit","tool_use_id":"c1","cwd":"/tmp/org/repo-a","timestamp":1766179010.5,"seq":3,"message":"SECRET_TEXT","tool_input":{"cmd":"ls"}}"#.utf8)
        let claudeEv = try #require(HookEventNormalizer.normalizeHook(invocation: claudeInv, rawJSON: claudeRaw, hostMetadata: host, nowMs: 999))
        #expect(claudeEv.validate().isEmpty)
        #expect(claudeEv.harness == .claudeCode)
        #expect(claudeEv.source == .hook)
        #expect(claudeEv.bot == nil)
        #expect(claudeEv.eventId == "ev-1")
        #expect(claudeEv.occurredAtMs == 1_766_179_010_500)
        #expect(claudeEv.seq == 3)
        #expect(claudeEv.sessionId == "s1")
        #expect(claudeEv.turnId == "t1")
        #expect(claudeEv.callId == "c1")
        #expect(claudeEv.cwdBasename == "repo-a")
        #expect(claudeEv.connectionId == "conn-gen-1")
        #expect(claudeEv.activity == .coding)
        #expect(claudeEv.hostBundle == "com.mitchellh.ghostty")
        #expect(claudeEv.hostPid == 4210)
        #expect(claudeEv.hostStartedAt == 1_766_178_000_000)

        let encoded = try #require(HookEventNormalizer.encodeEvent(claudeEv))
        let dict = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect((StageProtocol.forbiddenSensitiveFieldNames.intersection(dict.keys)).isEmpty)

        // Ambiguous Notification without notification_type MUST NOT synthesize asking
        let ambigNotif = HookEventNormalizer.normalizeHook(
            invocation: HookInvocation(mode: .claude),
            rawJSON: Data(#"{"hook_event_name":"Notification","session_id":"s1","message":"approve please"}"#.utf8),
            hostMetadata: nil,
            nowMs: 1000
        )
        #expect(ambigNotif == nil)

        // Missing session_id omitted (no "default" synthesis)
        let noSess = try #require(HookEventNormalizer.normalizeHook(
            invocation: HookInvocation(mode: .dsh),
            rawJSON: Data(#"{"hook_event_name":"UserPromptSubmit"}"#.utf8),
            hostMetadata: nil,
            nowMs: 1000
        ))
        #expect(noSess.sessionId == nil)
        #expect(noSess.harness == .deepseekHarness)

        // Codex legacy thread-id / turn-id / cwd / dropped last-assistant-message
        let codexEv = try #require(HookEventNormalizer.normalizeHook(
            invocation: HookInvocation(mode: .codex),
            rawJSON: Data(#"{"type":"agent-turn-complete","thread-id":"th1","turn-id":"tu1","cwd":"/tmp/x/codex-dir","last-assistant-message":"SECRET"}"#.utf8),
            hostMetadata: nil,
            nowMs: 1000
        ))
        #expect(codexEv.harness == .codex)
        #expect(codexEv.sessionId == "th1")
        #expect(codexEv.turnId == "tu1")
        #expect(codexEv.cwdBasename == "codex-dir")
        #expect(codexEv.state == .done)
        #expect(codexEv.outcome == .success)

        // Antigravity noise tool ignored; invocationNum maps to seq; USER_CANCELED maps to idle/cancellation
        #expect(HookEventNormalizer.normalizeHook(
            invocation: HookInvocation(mode: .antigravity, event: "PostToolUse"),
            rawJSON: Data(#"{"conversationId":"ag1","toolCall":{"name":"update_steps","id":"n1"}}"#.utf8),
            hostMetadata: nil,
            nowMs: 1000
        ) == nil)
        let agEv = try #require(HookEventNormalizer.normalizeHook(
            invocation: HookInvocation(mode: .antigravity, event: "Stop"),
            rawJSON: Data(#"{"conversationId":"ag1","invocationNum":4,"terminationReason":"TERMINATION_REASON_USER_CANCELED"}"#.utf8),
            hostMetadata: nil,
            nowMs: 1000
        ))
        #expect(agEv.seq == 4)
        #expect(agEv.state == .idle)
        #expect(agEv.outcome == .cancellation)

        // PostToolUse for asking tool downgrades to working/thinking
        let askDone = try #require(HookEventNormalizer.normalizeHook(
            invocation: HookInvocation(mode: .claude),
            rawJSON: Data(#"{"hook_event_name":"PostToolUse","tool_name":"AskUserQuestion","tool_use_id":"aq1"}"#.utf8),
            hostMetadata: nil,
            nowMs: 1000
        ))
        #expect(askDone.state == .working)
        #expect(askDone.activity == .thinking)

        // Bool seq rejected safely; ISO-8601 timestamp parsed
        let isoEv = try #require(HookEventNormalizer.normalizeHook(
            invocation: HookInvocation(mode: .gemini),
            rawJSON: Data(#"{"hook_event_name":"Notification","notification_type":"ToolPermission","seq":true,"timestamp":"2026-01-01T00:00:00Z"}"#.utf8),
            hostMetadata: nil,
            nowMs: 1000
        ))
        #expect(isoEv.seq == nil)
        #expect(isoEv.state == .asking)
        #expect(isoEv.occurredAtMs == 1_767_225_600_000)

        // OpenCode nested envelope & Cursor workspace_roots
        let ocEv = try #require(HookEventNormalizer.normalizeHook(
            invocation: HookInvocation(mode: .opencode),
            rawJSON: Data(#"{"event":{"id":"oc1","type":"session.status","properties":{"sessionID":"os1","status":{"type":"busy"}}}}"#.utf8),
            hostMetadata: nil,
            nowMs: 1000
        ))
        #expect(ocEv.eventId == "oc1")
        #expect(ocEv.sessionId == "os1")
        #expect(ocEv.state == .working)

        let cuEv = try #require(HookEventNormalizer.normalizeHook(
            invocation: HookInvocation(mode: .cursor),
            rawJSON: Data(#"{"hook_event_name":"beforeSubmitPrompt","conversation_id":"cu1","generation_id":"gen1","workspace_roots":["/tmp/w/cursor-app"]}"#.utf8),
            hostMetadata: nil,
            nowMs: 1000
        ))
        #expect(cuEv.turnId == "gen1")
        #expect(cuEv.cwdBasename == "cursor-app")
    }

    @Test("parent_session_id follows CLI > payload > ORCA_AGENT_SESSION_ID > ORCA_TERMINAL_HANDLE with strict sanitization")
    func parentSessionIdEnvPriorityAndSanitization() throws {
        let orcaUUID = "550e8400-e29b-41d4-a716-446655440000"
        let termHandle = "term-handle-42"
        let baseRaw = Data(#"{"hook_event_name":"PreToolUse","session_id":"cli-sess-1","tool_name":"Read"}"#.utf8)
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let token = String(repeating: "ab", count: 24)
        let tokenURL = try writePrivateToken(token, in: dir)

        // 1. ORCA_AGENT_SESSION_ID emits raw sanitized value (no extra prefix) and beats ORCA_TERMINAL_HANDLE
        let fakeHTTP1 = RecordingHTTPClient(result: .delivered(statusCode: 200))
        let dispatcher1 = LoopbackHookDispatcher(
            httpClient: fakeHTTP1,
            processProvider: FakeProcessProvider(startPID: 1, records: [:], bundleIds: [:]),
            nowMsProvider: { 1_766_179_010_000 }
        )
        let resAgent = StageHelperRuntime.run(
            arguments: ["--claude-hook"],
            environment: [
                "ORCA_PET_STAGE_TOKEN_PATH": tokenURL.path,
                "ORCA_AGENT_SESSION_ID": "  \(orcaUUID)  ",
                "ORCA_TERMINAL_HANDLE": termHandle
            ],
            readStdin: { _ in HookStdinReadResult(data: baseRaw) },
            dispatcher: dispatcher1
        )
        #expect(resAgent.exitCode == 0)
        #expect(fakeHTTP1.calls.count == 1)
        let agentJSON = try #require(JSONSerialization.jsonObject(with: fakeHTTP1.calls[0].body) as? [String: Any])
        #expect(agentJSON["parent_session_id"] as? String == orcaUUID)

        // 2. Fallback to ORCA_TERMINAL_HANDLE when ORCA_AGENT_SESSION_ID is absent or spaces-only
        for emptyAgent in [nil, "", "   "] as [String?] {
            var env = ["ORCA_TERMINAL_HANDLE": termHandle]
            if let emptyAgent {
                env["ORCA_AGENT_SESSION_ID"] = emptyAgent
            }
            let ev = try #require(HookEventNormalizer.normalizeHook(
                invocation: HookInvocation(mode: .codex),
                rawJSON: baseRaw,
                hostMetadata: nil,
                nowMs: 1000,
                environment: env
            ))
            #expect(ev.parentSessionId == termHandle)
        }

        // 3. Explicit CLI --parent-session-id beats payload and env; payload beats env
        let payloadWithParent = Data(#"{"hook_event_name":"PreToolUse","session_id":"cli-sess-1","parent_session_id":"payload-parent","tool_name":"Read"}"#.utf8)
        let evPayloadWins = try #require(HookEventNormalizer.normalizeHook(
            invocation: HookInvocation(mode: .claude),
            rawJSON: payloadWithParent,
            hostMetadata: nil,
            nowMs: 1000,
            environment: [
                "ORCA_AGENT_SESSION_ID": orcaUUID,
                "ORCA_TERMINAL_HANDLE": termHandle
            ]
        ))
        #expect(evPayloadWins.parentSessionId == "payload-parent")

        let evCLIWins = try #require(HookEventNormalizer.normalizeHook(
            invocation: HookInvocation(mode: .claude, overrides: HookOverrides(parentSessionId: "cli-parent")),
            rawJSON: payloadWithParent,
            hostMetadata: nil,
            nowMs: 1000,
            environment: [
                "ORCA_AGENT_SESSION_ID": orcaUUID,
                "ORCA_TERMINAL_HANDLE": termHandle
            ]
        ))
        #expect(evCLIWins.parentSessionId == "cli-parent")

        // 4. Malicious / control-char / bidi / slash / whitespace / over-length / "default" env values are rejected
        let badValues = [
            "bad\nline",
            "bad\u{0000}nul",
            "bad\u{007F}del",
            "bad\u{202E}bidi",
            "bad/slash",
            "bad\\backslash",
            "bad space",
            "default",
            String(repeating: "x", count: StageProtocol.maxIdentifierLength + 1),
            String(repeating: "y", count: 2048)
        ]
        for bad in badValues {
            let evBadAgent = try #require(HookEventNormalizer.normalizeHook(
                invocation: HookInvocation(mode: .claude),
                rawJSON: baseRaw,
                hostMetadata: nil,
                nowMs: 1000,
                environment: [
                    "ORCA_AGENT_SESSION_ID": bad,
                    "ORCA_TERMINAL_HANDLE": termHandle
                ]
            ))
            #expect(evBadAgent.parentSessionId == nil)

            let evBadTerm = try #require(HookEventNormalizer.normalizeHook(
                invocation: HookInvocation(mode: .claude),
                rawJSON: baseRaw,
                hostMetadata: nil,
                nowMs: 1000,
                environment: ["ORCA_TERMINAL_HANDLE": bad]
            ))
            #expect(evBadTerm.parentSessionId == nil)
        }

        // Exact maxIdentifierLength (128) is accepted
        let exact128 = String(repeating: "z", count: StageProtocol.maxIdentifierLength)
        let ev128 = try #require(HookEventNormalizer.normalizeHook(
            invocation: HookInvocation(mode: .gemini),
            rawJSON: baseRaw,
            hostMetadata: nil,
            nowMs: 1000,
            environment: ["ORCA_AGENT_SESSION_ID": exact128]
        ))
        #expect(ev128.parentSessionId == exact128)

        // 5. Absent env vars stay nil even when host metadata is Orca or cwd exists (standalone CLI never guessed)
        let orcaHost = HookHostMetadata(bundleId: "com.stablyai.orca", pid: 777, startedAtMs: 1_766_178_000_000, confidence: .exactPID)
        let rawWithCwd = Data(#"{"hook_event_name":"PreToolUse","session_id":"cli-solo","cwd":"/tmp/orca/repo","tool_name":"Read"}"#.utf8)
        let evStandalone = try #require(HookEventNormalizer.normalizeHook(
            invocation: HookInvocation(mode: .claude),
            rawJSON: rawWithCwd,
            hostMetadata: orcaHost,
            nowMs: 1000,
            environment: [:]
        ))
        #expect(evStandalone.parentSessionId == nil)

        // 6. Self-parenting and Orca-source legacy events never auto-fill parent_session_id from env
        let evSelf = try #require(HookEventNormalizer.normalizeHook(
            invocation: HookInvocation(mode: .claude),
            rawJSON: Data(#"{"hook_event_name":"PreToolUse","session_id":"550e8400-e29b-41d4-a716-446655440000","tool_name":"Read"}"#.utf8),
            hostMetadata: nil,
            nowMs: 1000,
            environment: ["ORCA_AGENT_SESSION_ID": orcaUUID]
        ))
        #expect(evSelf.parentSessionId == nil)

        let evOrcaLegacy = try #require(HookEventNormalizer.normalizeLegacyEvent(
            args: LegacyEventArgs(bot: "reviewer", state: .working, overrides: HookOverrides(source: "orca", sessionId: "orca-own-1")),
            hostMetadata: orcaHost,
            nowMs: 1000,
            environment: ["ORCA_AGENT_SESSION_ID": orcaUUID]
        ))
        #expect(evOrcaLegacy.source == .orca)
        #expect(evOrcaLegacy.parentSessionId == nil)

        let evHookLegacy = try #require(HookEventNormalizer.normalizeLegacyEvent(
            args: LegacyEventArgs(bot: "claude", state: .working, overrides: HookOverrides(sessionId: "legacy-cli-1")),
            hostMetadata: nil,
            nowMs: 1000,
            environment: ["ORCA_AGENT_SESSION_ID": orcaUUID]
        ))
        #expect(evHookLegacy.parentSessionId == orcaUUID)
    }

    // MARK: - Secure Token Reader & Direct Loopback Transport

    @Test("Token reader enforces O_NOFOLLOW, owner, 0600 permissions, and format")
    func tokenReaderSecurity() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let goodToken = String(repeating: "ab", count: 24)
        let goodURL = try writePrivateToken(goodToken, in: dir, mode: 0o600, name: "good.token")
        #expect(HookTokenReader.read(from: goodURL) == .ok(goodToken))
        #expect(HookTokenReader.read(from: dir.appendingPathComponent("missing.token")) == .missing)

        let insecureURL = try writePrivateToken(goodToken, in: dir, mode: 0o644, name: "insecure.token")
        #expect(HookTokenReader.read(from: insecureURL) == .insecurePermissions)

        let badFmtURL = try writePrivateToken("short", in: dir, mode: 0o600, name: "short.token")
        #expect(HookTokenReader.read(from: badFmtURL) == .invalidFormat)

        let symURL = dir.appendingPathComponent("link.token")
        try FileManager.default.createSymbolicLink(at: symURL, withDestinationURL: goodURL)
        #expect(HookTokenReader.read(from: symURL) == .unreadable)
    }

    @Test("LoopbackHookHTTPClient delivers Bearer POST, rejects 302 redirects, allowlists endpoints, and skips proxies")
    func loopbackHTTPClientBehavior() throws {
        let token = String(repeating: "cd", count: 24)
        let client = LoopbackHookHTTPClient()

        let okServer = try EphemeralLoopbackServer(statusLine: "HTTP/1.1 200 OK")
        let okPolicy = HookTransportPolicy(port: okServer.port, connectTimeoutSec: 0.5, requestTimeoutSec: 1.2)
        let res = client.post(endpoint: "/event", body: Data(#"{"v":2}"#.utf8), bearerToken: token, policy: okPolicy)
        #expect(okServer.wait())
        #expect(res == .delivered(statusCode: 200))
        let wire = String(decoding: okServer.receivedRaw, as: UTF8.self)
        #expect(wire.contains("POST /event HTTP/1.1"))
        #expect(wire.contains("Host: 127.0.0.1:\(okServer.port)"))
        #expect(wire.contains("Authorization: Bearer \(token)"))
        #expect(wire.contains("Content-Type: application/json"))

        let redirectServer = try EphemeralLoopbackServer(statusLine: "HTTP/1.1 302 Found")
        let rdPolicy = HookTransportPolicy(port: redirectServer.port, connectTimeoutSec: 0.5, requestTimeoutSec: 1.2)
        #expect(client.post(endpoint: "/event", body: Data("{}".utf8), bearerToken: token, policy: rdPolicy) == .httpStatus(302))
        #expect(redirectServer.wait())

        #expect(client.post(endpoint: "/config", body: Data("{}".utf8), bearerToken: token, policy: okPolicy) == .rejectedEndpoint)
        #expect(client.post(endpoint: "/event", body: Data(repeating: 0x61, count: StageProtocol.maxPayloadBytes + 1), bearerToken: token, policy: okPolicy) == .payloadTooLarge)
    }

    @Test("LoopbackHookDispatcher wires hook, legacy event, bubble, handoff, and strict/quiet error handling")
    func loopbackDispatcherEndToEnd() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let token = String(repeating: "ef", count: 24)
        let tokenURL = try writePrivateToken(token, in: dir)

        let fakeHTTP = RecordingHTTPClient(result: .delivered(statusCode: 200))
        let dispatcher = LoopbackHookDispatcher(
            httpClient: fakeHTTP,
            processProvider: FakeProcessProvider(startPID: 1, records: [:], bundleIds: [:]),
            nowMsProvider: { 1_766_179_010_000 }
        )

        let hookRes = StageHelperRuntime.run(
            arguments: ["--cursor-hook", "--connection-id", "conn-99"],
            environment: ["ORCA_PET_STAGE_PORT": "19882", "ORCA_PET_STAGE_TOKEN_PATH": tokenURL.path],
            readStdin: { _ in HookStdinReadResult(data: Data(#"{"hook_event_name":"beforeSubmitPrompt","conversation_id":"cu9"}"#.utf8)) },
            dispatcher: dispatcher
        )
        #expect(hookRes.exitCode == 0)
        #expect(hookRes.stdout == "{\"continue\": true}\n")
        #expect(hookRes.stderr == nil)
        #expect(fakeHTTP.calls.count == 1)
        #expect(fakeHTTP.calls[0].endpoint == "/event")

        // Strict legacy event without token returns exit 1; with --quiet returns exit 0
        let missingEnv = ["ORCA_PET_STAGE_TOKEN_PATH": dir.appendingPathComponent("absent.token").path]
        let strictMissing = StageHelperRuntime.run(
            arguments: ["--bot", "agent-a", "--state", "working"],
            environment: missingEnv,
            dispatcher: dispatcher
        )
        #expect(strictMissing.exitCode == 1)
        #expect(strictMissing.stderr?.contains("auth token not found") == true)

        let quietMissing = StageHelperRuntime.run(
            arguments: ["--bot", "agent-a", "--state", "working", "--quiet"],
            environment: missingEnv,
            dispatcher: dispatcher
        )
        #expect(quietMissing.exitCode == 0)
        #expect(quietMissing.stderr == nil)

        // Bubble & handoff hit /bubble and /interaction
        let env = ["ORCA_PET_STAGE_TOKEN_PATH": tokenURL.path]
        #expect(StageHelperRuntime.run(arguments: ["--bot", "b1", "--bubble", "Hi", "--duration", "4"], environment: env, dispatcher: dispatcher).exitCode == 0)
        #expect(StageHelperRuntime.run(arguments: ["--handoff", "a1", "b1", "delegate", "Check this"], environment: env, dispatcher: dispatcher).exitCode == 0)
        #expect(fakeHTTP.calls.map(\.endpoint) == ["/event", "/bubble", "/interaction"])

        let call = try #require(fakeHTTP.calls.last)
        let audit = InteractionAuditBuffer(emitOSLog: false)
        let server = StageRouteDispatcher(port: 19882, authToken: token,
            sessionStore: SessionStore(), snapshotContextProvider: { .default }, onVerifiedHandshake: { _, _, _ in },
            onOpenSettings: { true }, onSetOrcaPresentation: { .success($0) },
            onSnapshotUpdated: { _, _ in }, interactionAuditBuffer: audit)
        let response = server.handle(ParsedHTTPRequest(method: "POST", path: call.endpoint,
            headers: ["host": "127.0.0.1:19882", "authorization": "Bearer \(call.bearerToken)",
                      "content-type": "application/json"], body: call.body))
        #expect(response.statusCode == 200)
        #expect(audit.snapshot().last?.status == .accepted)
    }

    // MARK: - Legacy Parameter Compatibility & Pre-Scan

    @Test("Legacy CLI flags, positional forms, bubble, handoff, and --connection-id parse cleanly")
    func legacyParameterCompatibility() throws {
        let eventRes = HookAdapterParser.parse(
            arguments: [
                "--bot", "Agent Alpha",
                "--display-name", String(repeating: "D", count: 80),
                "--source", "orca-plugin",
                "--state", "working",
                "--activity", "coding",
                "--tool", "edit_file",
                "--tool-count", "4",
                "--big-task",
                "--host-app", "orca",
                "--connection-id", "conn-1",
                "--parent-session-id", "parent-1",
                "--cwd", "/tmp/org/demo-dir",
                "--call-id", "call-1",
                "--event-id", "evt-1",
                "--occurred-at-ms", "1766179010123",
                "--seq", "9",
                "--session-id", "sess-1",
                "--turn-id", "turn-2",
                "--message", "SECRET",
                "--quiet"
            ],
            environment: ["ORCA_PET_STAGE_PORT": "20123"]
        )
        guard case .success(.event(let ev)) = eventRes else {
            Issue.record("Expected .event, got \(eventRes)")
            return
        }
        #expect(ev.bot == "agent-alpha")
        #expect(ev.overrides.displayName?.count == 48)
        #expect(ev.overrides.hostBundle == nil) // "orca" is not a reverse-DNS bundle ID
        #expect(ev.overrides.connectionId == "conn-1")
        #expect(ev.overrides.parentSessionId == "parent-1")
        #expect(ev.overrides.cwdBasename == "demo-dir")
        #expect(ev.overrides.callId == "call-1")
        #expect(ev.overrides.eventId == "evt-1")
        #expect(ev.overrides.occurredAtMs == 1_766_179_010_123)
        #expect(ev.overrides.seq == 9)
        #expect(ev.bestEffort)
        #expect(ev.transport.port == 20123)

        // Pre-scan must skip values of new value options too
        #expect(
            HookAdapterParser.detectFailOpenHookMode(
                arguments: ["--bot", "a", "--connection-id", "--antigravity-hook", "--state", "done"]
            ) == nil
        )
        #expect(HookAdapterParser.parse(arguments: ["--", "agent-c", "idle"], environment: [:]) != .failure(.unknownOption))
        #expect(HookAdapterParser.parse(arguments: ["--help"], environment: [:]) == .success(.help))
        #expect(HookAdapterParser.parse(arguments: ["--handoff", "same", "same"], environment: [:]) == .failure(.invalidHandoff))
        #expect(HookAdapterParser.parse(arguments: ["--bot", "a", "--bubble", "   "], environment: [:]) == .failure(.invalidBubble))
    }

    @Test("Legacy Codex notify supports state arg, JSON arg without stdin wait, and oversized arg cap")
    func codexNotifyModes() {
        var stdinCalled = false
        let jsonRes = StageHelperRuntime.run(
            arguments: ["--codex-notify", #"{"type":"agent-turn-complete","thread-id":"x1"}"#],
            environment: [:],
            readStdin: { _ in
                stdinCalled = true
                return HookStdinReadResult(data: Data())
            },
            dispatcher: RecordingHookDispatcher(outcome: .delivered)
        )
        #expect(!stdinCalled)
        #expect(jsonRes.exitCode == 0)
        #expect(jsonRes.stdout == nil)
        #expect(jsonRes.stderr == nil)

        let hugeArg = "{\"type\":\"Stop\",\"pad\":\"" + String(repeating: "a", count: HookLimits.maxArgJSONBytes + 64) + "\"}"
        var stdinCalledOnHuge = false
        let hugeRun = StageHelperRuntime.run(
            arguments: ["--codex-notify", hugeArg],
            environment: [:],
            readStdin: { _ in
                stdinCalledOnHuge = true
                return HookStdinReadResult(data: Data())
            },
            dispatcher: RecordingHookDispatcher(outcome: .delivered)
        )
        #expect(!stdinCalledOnHuge)
        #expect(hugeRun.exitCode == 0)
        #expect(hugeRun.stderr == nil)
    }

    @Test("Hook modes fail open on invalid port, unknown flag, and strict dispatcher failure")
    func hookFailOpenGuarantees() {
        let dispatcher = RecordingHookDispatcher(outcome: .failedStrict(code: 1, message: "Bearer secret-token-999 /Users/alice/private"))
        let badPort = StageHelperRuntime.run(
            arguments: ["--antigravity-hook", "Stop"],
            environment: ["ORCA_PET_STAGE_PORT": "secret-not-a-port"],
            readStdin: { _ in HookStdinReadResult(data: Data()) },
            dispatcher: dispatcher
        )
        #expect(badPort.exitCode == 0)
        #expect(badPort.stdout == "{}\n")
        #expect(badPort.stderr == nil)
        #expect(dispatcher.calls.isEmpty)

        let unknownFlag = StageHelperRuntime.run(
            arguments: ["--future-flag-xyz", "--cursor-hook", "beforeSubmitPrompt"],
            environment: [:],
            readStdin: { _ in HookStdinReadResult(data: Data()) },
            dispatcher: dispatcher
        )
        #expect(unknownFlag.exitCode == 0)
        #expect(unknownFlag.stdout == "{\"continue\": true}\n")
        #expect(unknownFlag.stderr == nil)

        let strictFail = StageHelperRuntime.run(
            arguments: ["--claude-hook"],
            environment: [:],
            readStdin: { _ in HookStdinReadResult(data: Data(#"{"hook_event_name":"Stop"}"#.utf8)) },
            dispatcher: dispatcher
        )
        #expect(strictFail.exitCode == 0)
        #expect(strictFail.stdout == nil)
        #expect(strictFail.stderr == nil)
    }

    // MARK: - Bounded Stateless Stdin Reader & JSON Inspector

    @Test("Stdin reader handles EOF, chunked input, unclosed pipe timeout, truncation, invalid UTF-8, and regular files")
    func stdinReaderBehavior() throws {
        // Production defaults remain unchanged.
        #expect(HookStdinPolicy.default.maxBytes == 262_144)
        #expect(HookStdinPolicy.default.initialTimeoutMs == 350)
        #expect(HookStdinPolicy.default.chunkTimeoutMs == 120)
        #expect(HookStdinPolicy.default.totalTimeoutMs == 550)

        // 1. Empty EOF
        do {
            let pipe = try ManagedTestPipe()
            pipe.closeWriteEnd()
            defer { pipe.closeReadEnd() }
            let res = HookStdinReader.read(fd: pipe.readFD, policy: HookStdinPolicy(maxBytes: 128, initialTimeoutMs: 100, chunkTimeoutMs: 80, totalTimeoutMs: 300))
            #expect(res.data.isEmpty && !res.truncated && !res.timedOut && !res.readError)
        }

        // 2. Chunked delivery on a synchronized dedicated writer thread (per-fd F_SETNOSIGPIPE, idempotent join)
        do {
            let pipe = try ManagedTestPipe()
            let part1 = Data(#"{"hook_event_name":""#.utf8)
            let part2 = Data(#"Stop"}"#.utf8)
            let writer = ManagedPipeWriter(pipe: pipe, chunks: [part1, part2], interChunkDelayMs: 25)
            defer { #expect(writer.cancelAndJoinAfterClosingRead() != nil) }
            try #require(writer.didStart)
            let res = HookStdinReader.read(fd: pipe.readFD, policy: HookStdinPolicy(maxBytes: 256, initialTimeoutMs: 500, chunkTimeoutMs: 500, totalTimeoutMs: 1500))
            let writerOutcome = try #require(writer.waitForCompletion())
            let cleanupOutcome = try #require(writer.cancelAndJoinAfterClosingRead())
            #expect(res.utf8String == #"{"hook_event_name":"Stop"}"# && !res.truncated && !res.timedOut && !res.readError)
            #expect(writerOutcome == .completed(bytesWritten: part1.count + part2.count))
            #expect(cleanupOutcome == writerOutcome)
            #expect(writer.didFinish && writer.isWriteFDClosed)
        }

        // 3. Unclosed pipe with partial payload respects tight timeout bound
        do {
            let pipe = try ManagedTestPipe()
            defer {
                pipe.closeReadEnd()
                pipe.closeWriteEnd()
            }
            let payload = Data(#"{"hook_event_name":"PostToolUse"}"#.utf8)
            let writeFD = pipe.takeWriteFD()
            defer { if writeFD >= 0 { Darwin.close(writeFD) } }
            writeBytes(payload, to: writeFD)
            let t0 = DispatchTime.now().uptimeNanoseconds
            let res = HookStdinReader.read(fd: pipe.readFD, policy: HookStdinPolicy(maxBytes: 256, initialTimeoutMs: 150, chunkTimeoutMs: 80, totalTimeoutMs: 400))
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            #expect(res.data == payload && res.timedOut && !res.truncated && !res.readError && elapsedMs < 600.0)
        }

        // 4. Oversized pipe truncates cleanly and writer exits with completed or EPIPE (never SIGPIPE)
        do {
            let pipe = try ManagedTestPipe()
            let writer = ManagedPipeWriter(pipe: pipe, chunks: [Data(repeating: 0x41, count: 1024)])
            try #require(writer.didStart)
            let res = HookStdinReader.read(fd: pipe.readFD, policy: HookStdinPolicy(maxBytes: 128, initialTimeoutMs: 200, chunkTimeoutMs: 100, totalTimeoutMs: 400, chunkSizeBytes: 64))
            let writerOutcome = try #require(writer.cancelAndJoinAfterClosingRead())
            #expect(writer.didFinish && writer.isWriteFDClosed)
            #expect(res.data.count == 128 && res.truncated && !res.readError)
            switch writerOutcome {
            case .completed, .brokenPipe, .cancelled:
                break
            case .failed(let code, _):
                Issue.record("Unexpected writer errno: \(code)")
            }
        }

        // 5. Invalid UTF-8 replacement
        do {
            let pipe = try ManagedTestPipe()
            let writeFD = pipe.takeWriteFD()
            let badUTF8 = Data([0xFF, 0xFE, 0x41, 0x80])
            writeBytes(badUTF8, to: writeFD)
            Darwin.close(writeFD)
            defer { pipe.closeReadEnd() }
            let res = HookStdinReader.read(fd: pipe.readFD, policy: HookStdinPolicy(maxBytes: 64, initialTimeoutMs: 100, chunkTimeoutMs: 60, totalTimeoutMs: 200))
            #expect(res.utf8String.contains("A") && res.utf8String.contains("\u{FFFD}"))
        }

        // 6. Regular file redirection bounded by maxBytes
        do {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let fileURL = dir.appendingPathComponent("input.json")
            try Data(repeating: 0x7A, count: 300).write(to: fileURL)
            let fd = Darwin.open(fileURL.path, O_RDONLY)
            try #require(fd >= 0)
            defer { Darwin.close(fd) }
            let res = HookStdinReader.read(fd: fd, policy: HookStdinPolicy(maxBytes: 120, initialTimeoutMs: 100, chunkTimeoutMs: 60, totalTimeoutMs: 300, chunkSizeBytes: 64))
            #expect(res.data.count == 120 && res.truncated)
        }
        #expect(HookStdinReader.read(fd: -1).readError)
    }

    @Test("Delayed chunk past timeout returns EPIPE on closed pipe without SIGPIPE or hang")
    func delayedChunkTimeoutHandlesBrokenPipe() throws {
        // Confirm test runner did not silently mask SIGPIPE globally.
        var action = sigaction()
        #expect(sigaction(SIGPIPE, nil, &action) == 0)
        let currentHandler = unsafeBitCast(action.__sigaction_u.__sa_handler, to: UInt.self)
        let ignoreHandler = unsafeBitCast(SIG_IGN, to: UInt.self)
        #expect(currentHandler != ignoreHandler)

        let pipe = try ManagedTestPipe()
        let part1 = Data(#"{"hook_event_name":""#.utf8)
        let part2 = Data(#"Stop"}"#.utf8)
        // Deliberately delay part2 past chunkTimeoutMs (60ms) to exercise the exact closed-read-end write path.
        let writer = ManagedPipeWriter(pipe: pipe, chunks: [part1, part2], interChunkDelayMs: 220)
        defer { #expect(writer.cancelAndJoinAfterClosingRead() != nil) }
        try #require(writer.didStart)
        let t0 = DispatchTime.now().uptimeNanoseconds
        let res = HookStdinReader.read(fd: pipe.readFD, policy: HookStdinPolicy(maxBytes: 256, initialTimeoutMs: 200, chunkTimeoutMs: 60, totalTimeoutMs: 350))
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        pipe.closeReadEnd()

        #expect(res.data == part1)
        #expect(res.timedOut && !res.truncated && !res.readError)
        #expect(elapsedMs < 350.0)

        let outcome = try #require(writer.waitForCompletion(timeoutSec: 2.0))
        #expect(outcome == .brokenPipe(bytesWritten: part1.count))
        #expect(writer.didFinish && writer.isWriteFDClosed)
        #expect(writer.cancelAndJoinAfterClosingRead(timeoutSec: 0.1) == outcome)
    }

    @Test("Early EOF fails open and oversized blocked writer unblocks cleanly with EPIPE")
    func earlyCloseAndLargeBlockedWriter() throws {
        // Case A: early close mid-JSON fails open without firing dispatcher HTTP call
        let pipeA = try ManagedTestPipe()
        let partial = Data(#"{"hook_event_name":"PostToolUse""#.utf8)
        let writeFDA = pipeA.takeWriteFD()
        writeBytes(partial, to: writeFDA)
        Darwin.close(writeFDA)
        defer { pipeA.closeReadEnd() }

        let fakeHTTP = RecordingHTTPClient(result: .delivered(statusCode: 200))
        let dispatcher = LoopbackHookDispatcher(httpClient: fakeHTTP, processProvider: FakeProcessProvider(startPID: 1, records: [:], bundleIds: [:]))
        let runRes = StageHelperRuntime.run(
            arguments: ["--antigravity-hook", "PostToolUse"],
            environment: [:],
            stdinPolicy: HookStdinPolicy(maxBytes: 256, initialTimeoutMs: 150, chunkTimeoutMs: 80, totalTimeoutMs: 300),
            readStdin: { HookStdinReader.read(fd: pipeA.readFD, policy: $0) },
            dispatcher: dispatcher
        )
        #expect(runRes.exitCode == 0 && runRes.stdout == "{}\n" && runRes.stderr == nil)
        #expect(fakeHTTP.calls.isEmpty)

        // Case B: writer exceeds pipe buffer (256 KiB); closing read end after truncation unblocks with EPIPE (no deadlock/SIGPIPE)
        let pipeB = try ManagedTestPipe()
        let largePayload = Data(repeating: 0x42, count: 256 * 1024)
        let writerB = ManagedPipeWriter(pipe: pipeB, chunks: [largePayload])
        try #require(writerB.didStart)
        let resB = HookStdinReader.read(fd: pipeB.readFD, policy: HookStdinPolicy(maxBytes: 128, initialTimeoutMs: 200, chunkTimeoutMs: 100, totalTimeoutMs: 400, chunkSizeBytes: 64))
        let outcomeB = try #require(writerB.cancelAndJoinAfterClosingRead(timeoutSec: 2.0))
        #expect(writerB.didFinish && writerB.isWriteFDClosed)
        #expect(resB.data.count == 128 && resB.truncated && !resB.readError)
        switch outcomeB {
        case .brokenPipe, .cancelled, .completed:
            break
        case .failed(let code, _):
            Issue.record("Unexpected large writer errno: \(code)")
        }
    }

    @Test("Multi-segment chunked input reassembles identically across small read buffers")
    func multiSegmentChunkedReassembly() throws {
        let pipe = try ManagedTestPipe()
        let chunks = [
            Data(#"{"hook_"#.utf8),
            Data(#"event_name":"#.utf8),
            Data(#""PostTool"#.utf8),
            Data(#"Use","ses"#.utf8),
            Data(#"sion_id":"s9"}"#.utf8)
        ]
        let expected = chunks.reduce(Data(), +)
        let writer = ManagedPipeWriter(pipe: pipe, chunks: chunks, interChunkDelayMs: 10)
        defer { #expect(writer.cancelAndJoinAfterClosingRead() != nil) }
        try #require(writer.didStart)
        let res = HookStdinReader.read(fd: pipe.readFD, policy: HookStdinPolicy(maxBytes: 256, initialTimeoutMs: 500, chunkTimeoutMs: 500, totalTimeoutMs: 1500, chunkSizeBytes: 8))
        let outcome = try #require(writer.waitForCompletion())
        let cleanupOutcome = try #require(writer.cancelAndJoinAfterClosingRead())
        #expect(res.data == expected && !res.truncated && !res.timedOut && !res.readError)
        #expect(outcome == .completed(bytesWritten: expected.count))
        #expect(cleanupOutcome == outcome)
        #expect(writer.didFinish && writer.isWriteFDClosed)
    }

    @Test("ManagedPipeWriter and EphemeralLoopbackServer joins are idempotent and surface real timeouts")
    func idempotentJoinsAndVisibleTimeout() throws {
        // 1. Repeated joins after completion return immediately without double-consuming a semaphore.
        let pipeDone = try ManagedTestPipe()
        let payload = Data("{\"ok\":true}".utf8)
        let doneWriter = ManagedPipeWriter(pipe: pipeDone, chunks: [payload])
        defer { #expect(doneWriter.cancelAndJoinAfterClosingRead() != nil) }
        try #require(doneWriter.didStart)
        let first = try #require(doneWriter.waitForCompletion(timeoutSec: 2.0))
        #expect(first == .completed(bytesWritten: payload.count))
        #expect(doneWriter.didFinish && doneWriter.isWriteFDClosed)

        let tRepeat = DispatchTime.now().uptimeNanoseconds
        #expect(doneWriter.waitForCompletion(timeoutSec: 2.0) == first)
        #expect(doneWriter.waitForCompletion(timeoutSec: 2.0) == first)
        #expect(doneWriter.cancelAndJoinAfterClosingRead(timeoutSec: 2.0) == first)
        #expect(doneWriter.cancelAndJoinAfterClosingRead(timeoutSec: 2.0) == first)
        let repeatMs = Double(DispatchTime.now().uptimeNanoseconds - tRepeat) / 1_000_000.0
        #expect(repeatMs < 250.0)
        #expect(pipeDone.readFD == -1)

        // 2. Bounded wait timeout returns nil visibly while writer is still active, then cancel+join completes cleanly.
        let pipeSlow = try ManagedTestPipe()
        let part1 = Data("{\"a\":".utf8)
        let part2 = Data("1}".utf8)
        let slowWriter = ManagedPipeWriter(pipe: pipeSlow, chunks: [part1, part2], interChunkDelayMs: 400)
        defer { #expect(slowWriter.cancelAndJoinAfterClosingRead() != nil) }
        try #require(slowWriter.didStart)
        // Wait until part1 is actually in the pipe so slowWriter is deterministically inside the inter-chunk delay.
        var pfd = pollfd(fd: pipeSlow.readFD, events: Int16(POLLIN), revents: 0)
        try #require(Darwin.poll(&pfd, 1, 1_000) > 0)

        let tTimeout = DispatchTime.now().uptimeNanoseconds
        #expect(slowWriter.waitForCompletion(timeoutSec: 0.04) == nil)
        let timeoutMs = Double(DispatchTime.now().uptimeNanoseconds - tTimeout) / 1_000_000.0
        #expect(!slowWriter.didFinish)
        #expect(timeoutMs < 250.0)

        let tCancel = DispatchTime.now().uptimeNanoseconds
        let cancelledOutcome = try #require(slowWriter.cancelAndJoinAfterClosingRead(timeoutSec: 2.0))
        let cancelMs = Double(DispatchTime.now().uptimeNanoseconds - tCancel) / 1_000_000.0
        #expect(cancelledOutcome == .cancelled(bytesWritten: part1.count))
        #expect(slowWriter.didFinish && slowWriter.isWriteFDClosed && pipeSlow.readFD == -1)
        #expect(cancelMs < 250.0)
        #expect(slowWriter.cancelAndJoinAfterClosingRead(timeoutSec: 0.05) == cancelledOutcome)

        // 3. EphemeralLoopbackServer.wait() is idempotent and deinit does not stall 1.0s.
        let tServer = DispatchTime.now().uptimeNanoseconds
        do {
            let server = try EphemeralLoopbackServer(statusLine: "HTTP/1.1 200 OK")
            let sock = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            try #require(sock >= 0)
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.stride)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = server.port.bigEndian
            addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)
            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.stride))
                }
            }
            try #require(rc == 0)
            Darwin.close(sock)
            #expect(server.wait(timeoutSec: 2.0))
            #expect(server.wait(timeoutSec: 2.0))
        }
        let serverElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - tServer) / 1_000_000.0
        #expect(serverElapsedMs < 500.0)
    }

    @Test("EphemeralLoopbackServer survives early client disconnect via per-socket SO_NOSIGPIPE")
    func ephemeralServerEarlyClientDisconnect() throws {
        let server = try EphemeralLoopbackServer(statusLine: "HTTP/1.1 200 OK")
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        try #require(sock >= 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.stride)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = server.port.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.stride))
            }
        }
        try #require(rc == 0)
        let partial = Array("POST /event HTTP/1.1\r\n".utf8)
        _ = Darwin.send(sock, partial, partial.count, 0)
        Darwin.close(sock)
        #expect(server.wait(timeoutSec: 2.0))
    }

    @Test("JSON inspector rejects excessive nesting, handles string braces, and extracts event names only")
    func jsonInspectorSafety() {
        let deep = Data((String(repeating: "[", count: 40) + String(repeating: "]", count: 40)).utf8)
        #expect(HookJSONInspector.exceedsMaxDepth(deep, maxDepth: 32))
        #expect(!HookJSONInspector.isValidJSONObject(deep, maxDepth: 32))
        #expect(HookJSONInspector.peekEventName(from: deep, maxDepth: 32) == nil)

        let stringWithBraces = Data(#"{"hook_event_name":"PostToolUse","text":"{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{{\"}"}"#.utf8)
        #expect(!HookJSONInspector.exceedsMaxDepth(stringWithBraces, maxDepth: 4))
        #expect(HookJSONInspector.peekEventName(from: stringWithBraces, maxDepth: 4) == "PostToolUse")

        let nested = Data(#"{"event":{"type":"permission.asked","properties":{"secret":"top-secret"}}}"#.utf8)
        #expect(HookJSONInspector.peekEventName(from: nested) == "permission.asked")
        #expect(HookJSONInspector.peekEventName(from: Data("{broken".utf8)) == nil)
        #expect(HookJSONInspector.peekEventName(from: Data(#"["not","object"]"#.utf8)) == nil)
    }

    @Test("Errors, descriptions, and diagnostics never leak secrets, tokens, stdin payloads, or personal home paths")
    func zeroSensitiveOutput() {
        let secret = "sk-test-super-secret-0123456789"
        let fakeHome = "/Users/exampleuser/.local/share/orca-pet-stage/auth.token"

        let portErr = StageHelperRuntime.run(
            arguments: ["--bot", "agent-a", "--state", "working"],
            environment: ["ORCA_PET_STAGE_PORT": secret],
            dispatcher: NoOpHookDispatcher()
        )
        #expect(portErr.exitCode == 2 && portErr.stderr?.contains(secret) == false)

        let flagErr = StageHelperRuntime.run(
            arguments: ["--\(secret)"],
            environment: [:],
            dispatcher: NoOpHookDispatcher()
        )
        #expect(flagErr.exitCode == 2 && flagErr.stderr?.contains(secret) == false)

        let strictErr = StageHelperRuntime.run(
            arguments: ["--bot", "agent-a", "--state", "working"],
            environment: [:],
            dispatcher: RecordingHookDispatcher(outcome: .failedStrict(code: 1, message: "auth Bearer \(secret) at \(fakeHome)"))
        )
        #expect(strictErr.exitCode == 1)
        #expect(strictErr.stderr?.contains(secret) == false)
        #expect(strictErr.stderr?.contains("/Users/exampleuser") == false)
        #expect(strictErr.stderr?.contains("[REDACTED]") == true)

        let policy = HookTransportPolicy(port: 19882, tokenPath: URL(fileURLWithPath: fakeHome))
        #expect(!policy.description.contains("/Users/exampleuser"))
        #expect(!HookStdinReadResult(data: Data(secret.utf8)).description.contains(secret))
    }

    @Test("HookAdapterParser supports --summary / --line and notify_user classifies as .asking")
    func testSummaryLineFlagsAndNotifyUser() throws {
        let parsedSummary = HookAdapterParser.parse(arguments: [
            "--bot", "codex",
            "--state", "done",
            "--summary", "完成了状态机重构"
        ])
        guard case .success(let mode1) = parsedSummary, case .event(let args1) = mode1 else {
            Issue.record("Expected event for --summary")
            return
        }
        #expect(args1.overrides.summary == "完成了状态机重构")

        let parsedLine = HookAdapterParser.parse(arguments: [
            "--bot", "codex",
            "--state", "done",
            "--line", "Read /Users/alice/secret.txt and fixed bug"
        ])
        guard case .success(let mode2) = parsedLine, case .event(let args2) = mode2 else {
            Issue.record("Expected event for --line")
            return
        }
        #expect(args2.overrides.summary == "Read and fixed bug")
        #expect(BotActivityKind.classify(toolName: "notify_user") == .asking)
    }
}
