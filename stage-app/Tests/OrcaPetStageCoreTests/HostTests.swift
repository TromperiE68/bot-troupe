import CoreGraphics
import Foundation
import Testing
@testable import OrcaPetStageCore

private final class FakeHostProcessInspector: HostProcessInspecting, @unchecked Sendable {
    var uid: UInt32
    var candidates: [HostProcessCandidate]
    var frontmost: HostProcessCandidate?

    init(
        uid: UInt32 = 501,
        candidates: [HostProcessCandidate] = [],
        frontmost: HostProcessCandidate? = nil
    ) {
        self.uid = uid
        self.candidates = candidates
        self.frontmost = frontmost
    }

    func currentUserID() -> UInt32 { uid }
    func runningCandidates() -> [HostProcessCandidate] { candidates }
    func frontmostCandidate() -> HostProcessCandidate? { frontmost }
}

private final class RecordingHostActivator: HostAppActivating, @unchecked Sendable {
    private(set) var calls: [(pid: Int32, bundleId: String)] = []
    var shouldSucceed: Bool

    init(shouldSucceed: Bool = true) {
        self.shouldSucceed = shouldSucceed
    }

    func activate(pid: Int32, bundleId: String) -> Bool {
        calls.append((pid: pid, bundleId: bundleId))
        return shouldSucceed
    }
}

@Suite("v0.5.0 Host Tracking, Binding Verification & Focus Tests")
struct HostTests {
    private let uid: UInt32 = 501
    private let baseTimeMs: Int64 = 1_766_178_000_000
    private let screenHeight: CGFloat = 900.0
    private let visibleFrame = CGRect(x: 0, y: 44, width: 1440, height: 832)

    private func makeCandidate(
        pid: Int32,
        bundleId: String,
        infoPlistBundleId: String? = nil,
        appName: String = "App",
        executablePath: String? = nil,
        startedAtMs: Int64? = 1_766_178_000_000,
        uid: UInt32 = 501,
        isRegularApp: Bool = true,
        isHidden: Bool = false,
        isTerminated: Bool = false
    ) -> HostProcessCandidate {
        let exec = executablePath ?? "/Applications/\(appName).app/Contents/MacOS/\(appName)"
        return HostProcessCandidate(
            pid: pid,
            uid: uid,
            bundleId: bundleId,
            infoPlistBundleId: infoPlistBundleId ?? bundleId,
            appName: appName,
            executablePath: exec,
            startedAtMs: startedAtMs,
            isRegularApp: isRegularApp,
            isHidden: isHidden,
            isTerminated: isTerminated
        )
    }

    private func makeWindow(
        pid: Int32,
        ownerName: String,
        bundleId: String,
        bounds: CGRect = CGRect(x: 60, y: 60, width: 1200, height: 760)
    ) -> CGWindowSnapshot {
        CGWindowSnapshot(
            ownerName: ownerName,
            ownerPID: pid,
            layer: 0,
            alpha: 1.0,
            cgBounds: bounds,
            ownerBundleId: bundleId
        )
    }

    private func makeSnapshot(
        language: StageLanguage = .zh,
        runtimeState: StageRuntimeState = .running,
        orcaSplitNamedBots: Bool = true,
        harnesses: [HarnessSnapshot]
    ) -> Snapshot {
        Snapshot(
            generatedAtMs: baseTimeMs + 10_000,
            runtimeState: runtimeState,
            visible: true,
            visibilityReason: "ok",
            language: language,
            harnesses: harnesses,
            orcaSplitNamedBots: orcaSplitNamedBots,
            diagnostics: DiagnosticsSummary(
                tokenHealth: .ok,
                uptimeSec: 12,
                configPathDisplay: "~/config-fixture/config.json",
                petAssetsCount: 1,
                usingProceduralFallback: true
            )
        )
    }

    private func makeHarness(
        _ harness: HarnessID,
        urgency: UrgencyLevel = .working,
        activity: BotActivityKind? = .coding,
        badgeCount: Int = 1,
        sessions: [SessionSnapshot] = [],
        namedBots: [NamedBotSnapshot] = [],
        pinned: Bool = false,
        hidden: Bool = false,
        hostBinding: HostBinding? = nil
    ) -> HarnessSnapshot {
        HarnessSnapshot(
            harness: harness,
            detected: true,
            connection: HarnessConnectionSnapshot(
                state: .connected,
                hookWrittenAtMs: baseTimeMs,
                lastHandshakeAtMs: baseTimeMs + 1_000,
                lastEventAtMs: baseTimeMs + 5_000
            ),
            urgency: urgency,
            activity: activity,
            activeSessionCount: sessions.filter { $0.urgency.isActive }.count,
            badgeCount: badgeCount,
            sessions: sessions,
            namedBots: namedBots,
            assignedPetPackId: "__procedural__",
            assignedPetName: "Fixture",
            isProcedural: true,
            pinnedAlwaysVisible: pinned,
            hidden: hidden,
            hostBinding: hostBinding
        )
    }

    private func makeSession(
        harness: HarnessID,
        sessionId: String,
        botNamespace: String? = nil,
        state: AgentEventState = .working,
        eventId: String = "evt-1",
        occurredAtMs: Int64? = nil,
        parentSessionId: String? = nil,
        hostBinding: HostBinding? = nil
    ) -> SessionSnapshot {
        SessionSnapshot(
            key: SessionKey(harness: harness, sessionId: sessionId, botNamespace: botNamespace),
            state: state,
            lastEventId: eventId,
            occurredAtMs: occurredAtMs ?? (baseTimeMs + 5_000),
            parentSessionId: parentSessionId,
            hostBinding: hostBinding
        )
    }

    // MARK: - 1. Presets, Reverse-DNS Allowlist & Path Guards

    @Test("Presets cover existing 6 GUI hosts plus Terminal, iTerm2, Ghostty, Warp, and VS Code; slugs rejected")
    func testPresetsAndBundleValidation() {
        let requiredBundles = [
            "com.stablyai.orca",
            "com.openai.codex",
            "com.anthropic.claudefordesktop",
            "com.deepseek.dsh",
            "com.todesktop.230313mzl4w4u92",
            "com.google.antigravity",
            "com.apple.Terminal",
            "com.googlecode.iterm2",
            "com.mitchellh.ghostty",
            "dev.warp.Warp-Stable",
            "com.microsoft.VSCode"
        ]
        for bundle in requiredBundles {
            #expect(WindowTrackerCore.validateReverseDNSBundleId(bundle) == bundle)
            #expect(WindowTrackerCore.isTrustedHostBundleId(bundle))
            #expect(WindowTrackerCore.defaultAllowedHostBundleIds.contains(bundle.lowercased()))
            #expect(WindowTrackerCore.displayName(forHostBundleId: bundle) != nil)
        }

        // All 13 extra candidate bundles aligned with Track 06 are accepted in trustedHostBundleIds.
        let extraTrack06Bundles = [
            "org.alacritty",
            "net.kovidgoyal.kitty",
            "com.github.wez.wezterm",
            "co.zeit.hyper",
            "org.tabby",
            "com.exafunction.windsurf",
            "dev.zed.Zed",
            "com.jetbrains.intellij",
            "com.jetbrains.pycharm",
            "com.jetbrains.WebStorm",
            "com.jetbrains.goland",
            "com.jetbrains.CLion",
            "com.jetbrains.RustRover"
        ]
        for bundle in extraTrack06Bundles {
            #expect(WindowTrackerCore.isTrustedHostBundleId(bundle))
            #expect(WindowTrackerCore.candidateHostBundleIds.contains(bundle.lowercased()))
        }

        // Harness slugs and arbitrary app names MUST never pass as bundle IDs.
        let invalidInputs = [
            "", "   ", "codex", "claude-code", "claude", "deepseek-harness", "dsh",
            "antigravity", "cursor", "gemini-cli", "gemini", "opencode", "orca", "external",
            "Terminal", "Ghostty", "Visual Studio Code", "Finder",
            ".com.apple.Terminal", "com.apple.Terminal.", "com..Terminal",
            "com.apple/Terminal", "com.apple Terminal", "com.apple.\nTerminal"
        ]
        for bad in invalidInputs {
            #expect(WindowTrackerCore.validateReverseDNSBundleId(bad) == nil)
            #expect(WindowTrackerCore.isTrustedHostBundleId(bad, customHostApps: [bad]) == false)
        }

        // Custom valid reverse-DNS bundle IDs are allowed explicitly.
        #expect(WindowTrackerCore.isTrustedHostBundleId("com.example.customterm") == false)
        #expect(WindowTrackerCore.isTrustedHostBundleId("com.example.customterm", customHostApps: ["com.example.customterm"]))

        // Executable path validation: System/Applications allowed, nested helpers & System/Library blocked.
        #expect(WindowTrackerCore.isTopLevelInteractiveAppPath("/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"))
        #expect(WindowTrackerCore.isTopLevelInteractiveAppPath("/Applications/Ghostty.app/Contents/MacOS/ghostty"))
        #expect(!WindowTrackerCore.isTopLevelInteractiveAppPath("/Applications/Code.app/Contents/Frameworks/Code Helper.app/Contents/MacOS/Code Helper"))
        #expect(!WindowTrackerCore.isTopLevelInteractiveAppPath("/Applications/Orca.app/Contents/PlugIns/Helper.app/Contents/MacOS/Helper"))
        #expect(!WindowTrackerCore.isTopLevelInteractiveAppPath("/Applications/Warp.app/Contents/XPCServices/Sub.app/Contents/MacOS/Sub"))
        #expect(!WindowTrackerCore.isTopLevelInteractiveAppPath("/Applications/Foo.app/Contents/Helpers/Tool.app/Contents/MacOS/Tool"))
        #expect(!WindowTrackerCore.isTopLevelInteractiveAppPath("/Applications/Foo.app/Contents/Library/LoginItems/Item.app/Contents/MacOS/Item"))
        #expect(!WindowTrackerCore.isTopLevelInteractiveAppPath("/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"))
        #expect(!WindowTrackerCore.isTopLevelInteractiveAppPath("/usr/bin/env"))
        #expect(!WindowTrackerCore.isTopLevelInteractiveAppPath("relative/Ghostty.app/Contents/MacOS/ghostty"))
        #expect(!WindowTrackerCore.isTopLevelInteractiveAppPath("/Applications/../Ghostty.app/Contents/MacOS/ghostty"))
    }

    // MARK: - 2. Exact PID, Tolerance, PID Reuse & Partial Pairing

    @Test("Exact PID focus verifies uid, bundle, Info.plist, PID, and start time within tolerance")
    func testExactPIDVerificationAndReuseGuard() {
        let ghostty = makeCandidate(
            pid: 200,
            bundleId: "com.mitchellh.ghostty",
            appName: "Ghostty",
            startedAtMs: baseTimeMs
        )
        let orca = makeCandidate(
            pid: 100,
            bundleId: "com.stablyai.orca",
            appName: "Orca",
            startedAtMs: baseTimeMs
        )
        let binding = HostBinding.fromEvent(
            hostBundle: "com.mitchellh.ghostty",
            hostPid: 200,
            hostStartedAtMs: baseTimeMs + 800 // within 1_000 ms tolerance
        )

        let okActivator = RecordingHostActivator()
        let okInspector = FakeHostProcessInspector(uid: uid, candidates: [orca, ghostty], frontmost: orca)
        let ok = WindowTrackerCore.focusHost(binding: binding, inspector: okInspector, activator: okActivator)
        #expect(ok.focused == true)
        #expect(ok.bundleId == "com.mitchellh.ghostty")
        #expect(ok.pid == 200)
        #expect(ok.contractResult == .focused(bundleId: "com.mitchellh.ghostty", pid: 200))
        #expect(ok.note?.contains("not guaranteed") == true)
        #expect(okActivator.calls.count == 1)
        #expect(okActivator.calls[0].pid == 200)

        // Exact boundary: 1_000 ms drift still matches; 1_001 ms drift MUST refuse even with another Ghostty running.
        let boundaryOk = makeCandidate(
            pid: 200,
            bundleId: "com.mitchellh.ghostty",
            appName: "Ghostty",
            startedAtMs: baseTimeMs + 1_800 // exactly 1_000 ms away from baseTimeMs + 800
        )
        let boundaryActivator = RecordingHostActivator()
        #expect(WindowTrackerCore.focusHost(
            binding: binding,
            inspector: FakeHostProcessInspector(uid: uid, candidates: [orca, boundaryOk]),
            activator: boundaryActivator
        ).focused == true)

        let reusedGhostty = makeCandidate(
            pid: 200,
            bundleId: "com.mitchellh.ghostty",
            appName: "Ghostty",
            startedAtMs: baseTimeMs + 1_801 // 1_001 ms away from baseTimeMs + 800
        )
        let otherGhostty = makeCandidate(
            pid: 201,
            bundleId: "com.mitchellh.ghostty",
            appName: "Ghostty",
            startedAtMs: baseTimeMs
        )
        let reuseActivator = RecordingHostActivator()
        let reuse = WindowTrackerCore.focusHost(
            binding: binding,
            inspector: FakeHostProcessInspector(uid: uid, candidates: [orca, reusedGhostty, otherGhostty]),
            activator: reuseActivator
        )
        #expect(reuse.focused == false)
        #expect(reuse.failure == .pidReuseDetected)
        #expect(reuse.contractResult == .unavailable(reason: .pidMismatch))
        #expect(reuseActivator.calls.isEmpty)

        // Bound PID exited while another instance of same bundle exists — MUST NOT degrade to loose bundle match.
        let exitActivator = RecordingHostActivator()
        let exited = WindowTrackerCore.focusHost(
            binding: binding,
            inspector: FakeHostProcessInspector(uid: uid, candidates: [orca, otherGhostty]),
            activator: exitActivator
        )
        #expect(exited.focused == false)
        #expect(exited.failure == .pidMismatch)
        #expect(exited.contractResult == .unavailable(reason: .pidMismatch))
        #expect(exitActivator.calls.isEmpty)

        // Bound PID completely gone -> hostNotRunning.
        let goneActivator = RecordingHostActivator()
        let gone = WindowTrackerCore.focusHost(
            binding: binding,
            inspector: FakeHostProcessInspector(uid: uid, candidates: [orca]),
            activator: goneActivator
        )
        #expect(gone.focused == false)
        #expect(gone.failure == .hostNotRunning)
        #expect(goneActivator.calls.isEmpty)

        // Partial PID pairings MUST fail instead of degrading to bundle-only.
        let partialFromEvent = HostBinding.fromEvent(
            hostBundle: "com.mitchellh.ghostty",
            hostPid: 200,
            hostStartedAtMs: nil
        )
        let partialHint = HostBinding(
            bundleId: "com.mitchellh.ghostty",
            pid: 200,
            startedAtMs: baseTimeMs,
            confidence: .terminalHint,
            verified: true
        )
        let unverifiedExact = HostBinding(
            bundleId: "com.mitchellh.ghostty",
            pid: 200,
            startedAtMs: baseTimeMs,
            confidence: .exactPID,
            verified: false
        )
        let partialActivator = RecordingHostActivator()
        let inspector = FakeHostProcessInspector(uid: uid, candidates: [ghostty])
        #expect(WindowTrackerCore.focusHost(binding: partialFromEvent, inspector: inspector, activator: partialActivator).failure == .partialPidPairing)
        #expect(WindowTrackerCore.focusHost(binding: partialHint, inspector: inspector, activator: partialActivator).failure == .partialPidPairing)
        #expect(WindowTrackerCore.focusHost(binding: unverifiedExact, inspector: inspector, activator: partialActivator).failure == .unbound)
        #expect(partialActivator.calls.isEmpty)
    }

    @Test("Extreme start timestamps never trap during tolerance comparison")
    func testExtremeTimestampNoOverflow() {
        let extreme = makeCandidate(
            pid: 300,
            bundleId: "com.apple.Terminal",
            appName: "Terminal",
            executablePath: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal",
            startedAtMs: Int64.max
        )
        let binding = HostBinding(
            bundleId: "com.apple.Terminal",
            pid: 300,
            startedAtMs: 1,
            confidence: .exactPID,
            verified: true
        )
        let activator = RecordingHostActivator()
        let res = WindowTrackerCore.focusHost(
            binding: binding,
            inspector: FakeHostProcessInspector(uid: uid, candidates: [extreme]),
            activator: activator
        )
        #expect(res.focused == false)
        #expect(res.failure == .pidReuseDetected)
        #expect(activator.calls.isEmpty)
    }

    // MARK: - 3. Forged Identity, Wrong User, Helper, Multiple Candidates & No Orca Fallback

    @Test("Rejects forged Info.plist, wrong user, helper apps, multiple candidates, untrusted bundles, and slugs")
    func testIdentityAndAmbiguityGuards() {
        let orca = makeCandidate(pid: 100, bundleId: "com.stablyai.orca", appName: "Orca")
        let bundleBinding = HostBinding(
            bundleId: "com.mitchellh.ghostty",
            confidence: .bundleOnly,
            verified: true
        )

        // Forged NSRunningApplication bundleId disagreeing with Info.plist.
        let forged = makeCandidate(
            pid: 200,
            bundleId: "com.mitchellh.ghostty",
            infoPlistBundleId: "com.evil.spoof",
            appName: "Ghostty"
        )
        let a1 = RecordingHostActivator()
        let r1 = WindowTrackerCore.focusHost(
            binding: bundleBinding,
            inspector: FakeHostProcessInspector(uid: uid, candidates: [orca, forged]),
            activator: a1
        )
        #expect(r1.focused == false)
        #expect(r1.failure == .bundleMismatch)
        #expect(a1.calls.isEmpty)

        // Wrong user (same bundle).
        let otherUser = makeCandidate(pid: 201, bundleId: "com.mitchellh.ghostty", appName: "Ghostty", uid: 502)
        let a2 = RecordingHostActivator()
        let r2 = WindowTrackerCore.focusHost(
            binding: bundleBinding,
            inspector: FakeHostProcessInspector(uid: uid, candidates: [orca, otherUser]),
            activator: a2
        )
        #expect(r2.focused == false)
        #expect(r2.failure == .userMismatch)
        #expect(a2.calls.isEmpty)

        // Other user regular app conflict alongside current user's instance.
        let ownGhostty = makeCandidate(pid: 202, bundleId: "com.mitchellh.ghostty", appName: "Ghostty", uid: 501)
        let a2b = RecordingHostActivator()
        let r2b = WindowTrackerCore.focusHost(
            binding: bundleBinding,
            inspector: FakeHostProcessInspector(uid: uid, candidates: [ownGhostty, otherUser]),
            activator: a2b
        )
        #expect(r2b.focused == false)
        #expect(r2b.failure == .userMismatch)
        #expect(a2b.calls.isEmpty)

        // Nested Electron helper only -> rejected.
        let helperOnly = makeCandidate(
            pid: 203,
            bundleId: "com.microsoft.VSCode",
            appName: "Code Helper",
            executablePath: "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper.app/Contents/MacOS/Code Helper",
            isRegularApp: false
        )
        let vscodeBinding = HostBinding(bundleId: "com.microsoft.VSCode", confidence: .bundleOnly, verified: true)
        let a3 = RecordingHostActivator()
        let r3 = WindowTrackerCore.focusHost(
            binding: vscodeBinding,
            inspector: FakeHostProcessInspector(uid: uid, candidates: [orca, helperOnly]),
            activator: a3
        )
        #expect(r3.focused == false)
        #expect(r3.failure == .helperOrNonRegularApp)
        #expect(a3.calls.isEmpty)

        // Single legitimate VS Code main app alongside its helper -> ignores helper, focuses main PID.
        let vscodeMain = makeCandidate(
            pid: 204,
            bundleId: "com.microsoft.VSCode",
            appName: "Visual Studio Code",
            executablePath: "/Applications/Visual Studio Code.app/Contents/MacOS/Electron"
        )
        let a3b = RecordingHostActivator()
        let r3b = WindowTrackerCore.focusHost(
            binding: vscodeBinding,
            inspector: FakeHostProcessInspector(uid: uid, candidates: [orca, helperOnly, vscodeMain]),
            activator: a3b
        )
        #expect(r3b.focused == true)
        #expect(r3b.pid == 204)
        #expect(a3b.calls.count == 1)

        // Multiple legitimate same-user regular instances -> ambiguous, refuse to guess.
        let g1 = makeCandidate(pid: 210, bundleId: "com.mitchellh.ghostty", appName: "Ghostty")
        let g2 = makeCandidate(pid: 211, bundleId: "com.mitchellh.ghostty", appName: "Ghostty")
        let a4 = RecordingHostActivator()
        let r4 = WindowTrackerCore.focusHost(
            binding: bundleBinding,
            inspector: FakeHostProcessInspector(uid: uid, candidates: [orca, g1, g2]),
            activator: a4
        )
        #expect(r4.focused == false)
        #expect(r4.failure == .ambiguousMultipleInstances)
        #expect(r4.candidateCount == 2)
        #expect(a4.calls.isEmpty)

        // Untrusted bundle, harness slug, and unbound -> NEVER fall back to Orca.
        let untrusted = HostBinding(bundleId: "com.apple.Safari", confidence: .bundleOnly, verified: true)
        let slug = HostBinding(bundleId: "codex", confidence: .bundleOnly, verified: true)
        let barePid = HostBinding(bundleId: nil, pid: 100, startedAtMs: baseTimeMs, confidence: .exactPID, verified: true)
        let a5 = RecordingHostActivator()
        let orcaOnly = FakeHostProcessInspector(uid: uid, candidates: [orca])
        #expect(WindowTrackerCore.focusHost(binding: untrusted, inspector: orcaOnly, activator: a5).failure == .untrustedHost)
        #expect(WindowTrackerCore.focusHost(binding: slug, inspector: orcaOnly, activator: a5).failure == .invalidBundleId)
        #expect(WindowTrackerCore.focusHost(binding: barePid, inspector: orcaOnly, activator: a5).failure == .invalidBundleId)
        #expect(WindowTrackerCore.focusHost(binding: .unbound, inspector: orcaOnly, activator: a5).failure == .unbound)
        #expect(a5.calls.isEmpty)

        // Activator returning false propagates .activationFailed.
        let failActivator = RecordingHostActivator(shouldSucceed: false)
        let rFail = WindowTrackerCore.focusHost(
            binding: bundleBinding,
            inspector: FakeHostProcessInspector(uid: uid, candidates: [g1]),
            activator: failActivator
        )
        #expect(rFail.focused == false)
        #expect(rFail.failure == .activationFailed)
        #expect(failActivator.calls.count == 1)
    }

    // MARK: - 4. Double-Click Winner & Menu Specific Session

    @Test("Double-click focuses winning session; menu focuses explicit session; never falls back to Orca or losing host")
    func testFocusTargetAndFocusSession() {
        let orca = makeCandidate(pid: 100, bundleId: "com.stablyai.orca", appName: "Orca")
        let ghostty = makeCandidate(pid: 200, bundleId: "com.mitchellh.ghostty", appName: "Ghostty")
        let iterm = makeCandidate(pid: 300, bundleId: "com.googlecode.iterm2", appName: "iTerm2")

        let ghosttyBinding = HostBinding.fromEvent(hostBundle: "com.mitchellh.ghostty", hostPid: 200, hostStartedAtMs: baseTimeMs)
        let itermBinding = HostBinding.fromEvent(hostBundle: "com.googlecode.iterm2", hostPid: 300, hostStartedAtMs: baseTimeMs)

        let sWorking = makeSession(harness: .codex, sessionId: "s-work", state: .working, eventId: "e1", occurredAtMs: baseTimeMs + 9_000, hostBinding: ghosttyBinding)
        let sAsking = makeSession(harness: .codex, sessionId: "s-ask", state: .asking, eventId: "e2", occurredAtMs: baseTimeMs + 5_000, hostBinding: itermBinding)
        let codex = makeHarness(.codex, urgency: .asking, activity: .asking, badgeCount: 2, sessions: [sWorking, sAsking])

        let snapshot = makeSnapshot(harnesses: [codex])
        let inspector = FakeHostProcessInspector(uid: uid, candidates: [orca, ghostty, iterm], frontmost: ghostty)

        // Double-click picks winning asking session (iTerm2), NOT the newer working session (Ghostty).
        let aWin = RecordingHostActivator()
        let winOutcome = WindowTrackerCore.focusTarget(target: .harness(.codex), snapshot: snapshot, inspector: inspector, activator: aWin)
        #expect(winOutcome.focused == true)
        #expect(winOutcome.bundleId == "com.googlecode.iterm2")
        #expect(winOutcome.pid == 300)

        // Menu picks explicit Ghostty session -> focuses Ghostty.
        let aMenu = RecordingHostActivator()
        let menuOutcome = WindowTrackerCore.focusSession(key: sWorking.key, snapshot: snapshot, inspector: inspector, activator: aMenu)
        #expect(menuOutcome.focused == true)
        #expect(menuOutcome.bundleId == "com.mitchellh.ghostty")
        #expect(menuOutcome.pid == 200)

        // Winning session is unbound (SSH) while losing session has Ghostty -> MUST refuse, never borrow loser's host or Orca.
        let sAskUnbound = makeSession(harness: .claudeCode, sessionId: "s-ssh", state: .asking, eventId: "e3", occurredAtMs: baseTimeMs + 5_000, hostBinding: .unbound)
        let sWorkLocal = makeSession(harness: .claudeCode, sessionId: "s-local", state: .working, eventId: "e4", occurredAtMs: baseTimeMs + 8_000, hostBinding: ghosttyBinding)
        let claude = makeHarness(.claudeCode, urgency: .asking, badgeCount: 2, sessions: [sAskUnbound, sWorkLocal])
        let snap2 = makeSnapshot(harnesses: [claude])
        let aUnbound = RecordingHostActivator()
        let unboundOutcome = WindowTrackerCore.focusTarget(target: .harness(.claudeCode), snapshot: snap2, inspector: inspector, activator: aUnbound)
        #expect(unboundOutcome.focused == false)
        #expect(unboundOutcome.failure == .unbound)
        #expect(aUnbound.calls.isEmpty)

        // Unknown target, external harness, or non-existent session key -> NEVER jump to Orca.
        let aUnknown = RecordingHostActivator()
        #expect(WindowTrackerCore.focusTarget(target: .harness(.external), snapshot: snap2, inspector: inspector, activator: aUnknown).failure == .unbound)
        #expect(WindowTrackerCore.focusTarget(target: .orcaBot(botId: "missing"), snapshot: snap2, inspector: inspector, activator: aUnknown).failure == .unbound)
        #expect(WindowTrackerCore.focusSession(key: SessionKey(harness: .codex, sessionId: "nope"), snapshot: snap2, inspector: inspector, activator: aUnknown).failure == .unbound)
        #expect(aUnknown.calls.isEmpty)
    }

    // MARK: - 5. Cross-Terminal Same Tool, Global Arbitration, Switching & Desktop Mode

    @Test("Follow mode tracks any valid bound foreground host, switches cleanly, and preserves global arbitration")
    func testCrossTerminalSameToolAndGlobalArbitration() {
        let terminal = makeCandidate(
            pid: 101,
            bundleId: "com.apple.Terminal",
            appName: "Terminal",
            executablePath: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"
        )
        let ghostty = makeCandidate(pid: 202, bundleId: "com.mitchellh.ghostty", appName: "Ghostty")
        let iterm = makeCandidate(pid: 303, bundleId: "com.googlecode.iterm2", appName: "iTerm2")
        let safari = makeCandidate(pid: 404, bundleId: "com.apple.Safari", appName: "Safari")

        let wTerm = makeWindow(pid: 101, ownerName: "Terminal", bundleId: "com.apple.Terminal", bounds: CGRect(x: 10, y: 20, width: 900, height: 600))
        let wGhostty = makeWindow(pid: 202, ownerName: "Ghostty", bundleId: "com.mitchellh.ghostty", bounds: CGRect(x: 200, y: 80, width: 1000, height: 700))
        let windows = [wTerm, wGhostty]

        let sTerm = makeSession(
            harness: .claudeCode,
            sessionId: "term-1",
            state: .working,
            eventId: "e1",
            hostBinding: HostBinding.fromEvent(hostBundle: "com.apple.Terminal", hostPid: 101, hostStartedAtMs: baseTimeMs)
        )
        let sGhostty = makeSession(
            harness: .claudeCode,
            sessionId: "ghostty-1",
            state: .asking,
            eventId: "e2",
            hostBinding: HostBinding.fromEvent(hostBundle: "com.mitchellh.ghostty", hostPid: 202, hostStartedAtMs: baseTimeMs)
        )
        let claude = makeHarness(.claudeCode, urgency: .asking, activity: .asking, badgeCount: 2, sessions: [sTerm, sGhostty])
        let snapshot = makeSnapshot(harnesses: [claude])

        // Terminal frontmost -> visible on Terminal, action keeps GLOBAL asking arbitration + winning Ghostty binding.
        let dTerm = WindowTrackerCore.evaluateDisplay(
            snapshot: snapshot,
            context: StageDisplayContext(
                displayMode: .follow,
                frontmost: terminal,
                runningCandidates: [terminal, ghostty, iterm, safari],
                windows: windows,
                ownPID: 999,
                currentUID: uid,
                primaryScreenHeight: screenHeight,
                activeScreenVisibleFrame: visibleFrame
            )
        )
        #expect(dTerm.visible == true)
        #expect(dTerm.visibleEntityIds == ["claude-code"])
        #expect(dTerm.windowDecision.activeHost == "terminal")
        #expect(dTerm.windowDecision.activeHostPID == 101)
        #expect(dTerm.entities[0].urgency == .asking)
        #expect(dTerm.entities[0].badgeCount == 2)
        #expect(dTerm.entities[0].winningSessionKey == sGhostty.key)
        #expect(dTerm.entities[0].winningHostBinding?.bundleId == "com.mitchellh.ghostty")
        #expect(dTerm.unrecognizedHostHints.isEmpty)

        // Ghostty frontmost -> visible on Ghostty, frame moves to Ghostty.
        let dGhostty = WindowTrackerCore.evaluateDisplay(
            snapshot: snapshot,
            context: StageDisplayContext(
                displayMode: .follow,
                frontmost: ghostty,
                runningCandidates: [terminal, ghostty, iterm, safari],
                windows: windows,
                ownPID: 999,
                currentUID: uid,
                primaryScreenHeight: screenHeight,
                activeScreenVisibleFrame: visibleFrame
            )
        )
        #expect(dGhostty.visible == true)
        #expect(dGhostty.windowDecision.activeHost == "ghostty")
        #expect(dGhostty.windowDecision.activeHostPID == 202)
        #expect(dGhostty.windowDecision.orcaAppKitFrame?.minX == 200)

        // Unrelated iTerm2 (no session bound to iTerm2) -> hidden!
        let dIterm = WindowTrackerCore.evaluateDisplay(
            snapshot: snapshot,
            context: StageDisplayContext(
                displayMode: .follow,
                frontmost: iterm,
                runningCandidates: [terminal, ghostty, iterm, safari],
                windows: windows,
                ownPID: 999,
                currentUID: uid,
                primaryScreenHeight: screenHeight,
                activeScreenVisibleFrame: visibleFrame
            )
        )
        #expect(dIterm.visible == false)
        #expect(dIterm.reason == "host_not_frontmost")

        // Safari frontmost in follow mode -> hidden.
        let dSafari = WindowTrackerCore.evaluateDisplay(
            snapshot: snapshot,
            context: StageDisplayContext(
                displayMode: .follow,
                frontmost: safari,
                runningCandidates: [terminal, ghostty, iterm, safari],
                windows: windows,
                ownPID: 999,
                currentUID: uid,
                primaryScreenHeight: screenHeight,
                activeScreenVisibleFrame: visibleFrame
            )
        )
        #expect(dSafari.visible == false)

        // Desktop mode with Safari frontmost -> cross-app visible!
        let dDesktop = WindowTrackerCore.evaluateDisplay(
            snapshot: snapshot,
            context: StageDisplayContext(
                displayMode: .desktop,
                frontmost: safari,
                runningCandidates: [terminal, ghostty, iterm, safari],
                windows: windows,
                ownPID: 999,
                currentUID: uid,
                primaryScreenHeight: screenHeight,
                activeScreenVisibleFrame: visibleFrame
            )
        )
        #expect(dDesktop.visible == true)
        #expect(dDesktop.visibleEntityIds == ["claude-code"])
        #expect(dDesktop.reason == "desktop")
    }

    // MARK: - 6. SSH / tmux / Remote / Unreliable Binding, Lock, Fullscreen & Reuse in Display

    @Test("SSH/tmux/unrecognized bindings show temporarily with concise hint and obey lock/fullscreen suppression")
    func testUnboundTemporaryVisibilityAndSuppression() {
        let safari = makeCandidate(pid: 404, bundleId: "com.apple.Safari", appName: "Safari")
        let sshSession = makeSession(harness: .codex, sessionId: "ssh-1", state: .working, hostBinding: .unbound)
        let tmuxHarness = makeHarness(.codex, urgency: .working, sessions: [sshSession])
        let forgedHarness = makeHarness(
            .geminiCLI,
            urgency: .working,
            sessions: [makeSession(
                harness: .geminiCLI,
                sessionId: "forg-1",
                state: .working,
                hostBinding: HostBinding(bundleId: "com.evil.untrusted", confidence: .bundleOnly, verified: true)
            )]
        )
        let snapZh = makeSnapshot(language: .zh, harnesses: [tmuxHarness, forgedHarness])

        let dZh = WindowTrackerCore.evaluateDisplay(
            snapshot: snapZh,
            context: StageDisplayContext(
                displayMode: .follow,
                frontmost: safari,
                runningCandidates: [safari],
                ownPID: 999,
                currentUID: uid,
                activeScreenVisibleFrame: visibleFrame
            )
        )
        #expect(dZh.visible == true)
        #expect(Set(dZh.visibleEntityIds) == Set(["codex", "gemini-cli"]))
        #expect(dZh.unrecognizedHostHints["codex"] == "未识别终端")
        #expect(dZh.unrecognizedHostHints["gemini-cli"] == "未识别终端")
        #expect(dZh.entities.allSatisfy { $0.temporarilyVisibleUnbound })

        // English concise hint
        let snapEn = makeSnapshot(language: .en, harnesses: [tmuxHarness])
        let dEn = WindowTrackerCore.evaluateDisplay(
            snapshot: snapEn,
            context: StageDisplayContext(
                displayMode: .follow,
                frontmost: safari,
                runningCandidates: [safari],
                ownPID: 999,
                currentUID: uid,
                activeScreenVisibleFrame: visibleFrame
            )
        )
        #expect(dEn.unrecognizedHostHints["codex"] == "Unrecognized terminal")

        // Lock screen and fullscreen suppress BOTH follow (unbound temp) and desktop modes.
        for mode in [DisplayMode.follow, DisplayMode.desktop] {
            let locked = WindowTrackerCore.evaluateDisplay(
                snapshot: snapZh,
                context: StageDisplayContext(
                    displayMode: mode,
                    frontmost: safari,
                    runningCandidates: [safari],
                    ownPID: 999,
                    currentUID: uid,
                    isScreenLocked: true
                )
            )
            #expect(locked.visible == false)
            #expect(locked.reason == "screen_locked")

            let fs = WindowTrackerCore.evaluateDisplay(
                snapshot: snapZh,
                context: StageDisplayContext(
                    displayMode: mode,
                    frontmost: safari,
                    runningCandidates: [safari],
                    ownPID: 999,
                    currentUID: uid,
                    isFullscreenOccluded: true
                )
            )
            #expect(fs.visible == false)
            #expect(fs.reason == "fullscreen_occluded")
        }

        // PID reuse in follow mode refuses to show on the reused process.
        let reused = makeCandidate(pid: 200, bundleId: "com.mitchellh.ghostty", appName: "Ghostty", startedAtMs: baseTimeMs + 9_000)
        let exactHarness = makeHarness(
            .codex,
            urgency: .working,
            sessions: [makeSession(
                harness: .codex,
                sessionId: "s-reuse",
                state: .working,
                hostBinding: HostBinding.fromEvent(hostBundle: "com.mitchellh.ghostty", hostPid: 200, hostStartedAtMs: baseTimeMs)
            )]
        )
        let dReuse = WindowTrackerCore.evaluateDisplay(
            snapshot: makeSnapshot(harnesses: [exactHarness]),
            context: StageDisplayContext(
                displayMode: .follow,
                frontmost: reused,
                runningCandidates: [reused],
                windows: [makeWindow(pid: 200, ownerName: "Ghostty", bundleId: "com.mitchellh.ghostty")],
                ownPID: 999,
                currentUID: uid
            )
        )
        #expect(dReuse.visible == false)
        #expect(dReuse.entities[0].reason == "host_pid_mismatch")

        // Multiple candidates for bundle-only binding in follow mode -> refused as host_ambiguous.
        let g1 = makeCandidate(pid: 210, bundleId: "com.mitchellh.ghostty", appName: "Ghostty")
        let g2 = makeCandidate(pid: 211, bundleId: "com.mitchellh.ghostty", appName: "Ghostty")
        let bundleHarness = makeHarness(
            .codex,
            urgency: .working,
            sessions: [makeSession(
                harness: .codex,
                sessionId: "s-amb",
                state: .working,
                hostBinding: HostBinding(bundleId: "com.mitchellh.ghostty", confidence: .bundleOnly, verified: true)
            )]
        )
        let dAmb = WindowTrackerCore.evaluateDisplay(
            snapshot: makeSnapshot(harnesses: [bundleHarness]),
            context: StageDisplayContext(
                displayMode: .follow,
                frontmost: g1,
                runningCandidates: [g1, g2],
                windows: [makeWindow(pid: 210, ownerName: "Ghostty", bundleId: "com.mitchellh.ghostty")],
                ownPID: 999,
                currentUID: uid
            )
        )
        #expect(dAmb.visible == false)
        #expect(dAmb.entities[0].reason == "host_ambiguous")
    }

    // MARK: - 7. Nested Orca, Orca Split/Merged, Pinned, Interaction Grace & Occlusion

    @Test("Nested Orca child sessions are suppressed while standalone CLI sessions inside Orca stay visible")
    func testNestedOrcaSuppressionAndSplitBots() {
        let orcaApp = makeCandidate(pid: 100, bundleId: "com.stablyai.orca", appName: "Orca")
        let orcaWin = makeWindow(pid: 100, ownerName: "Orca", bundleId: "com.stablyai.orca")
        let orcaBinding = HostBinding.fromEvent(hostBundle: "com.stablyai.orca", hostPid: 100, hostStartedAtMs: baseTimeMs)

        let orcaSession = makeSession(harness: .orca, sessionId: "orca-parent-1", botNamespace: "builder", state: .working, hostBinding: nil)
        let namedBot = NamedBotSnapshot(
            botId: "builder",
            displayName: "Builder",
            accentColorHex: "#5E90B5",
            urgency: .working,
            badgeCount: 1,
            sessions: [orcaSession],
            assignedPetPackId: "__procedural__",
            assignedPetName: "Fixture",
            isProcedural: true
        )
        let orcaHarness = makeHarness(.orca, urgency: .working, namedBots: [namedBot], hostBinding: orcaBinding)

        // Nested child session references active Orca session -> MUST suppress duplicate standalone pet.
        let nestedClaude = makeHarness(
            .claudeCode,
            urgency: .working,
            sessions: [makeSession(
                harness: .claudeCode,
                sessionId: "child-1",
                state: .working,
                parentSessionId: "orca-parent-1",
                hostBinding: orcaBinding
            )]
        )
        // Independent CLI session running inside Orca's terminal (NO parentSessionId) -> visible & focuses Orca legitimately.
        let independentCodex = makeHarness(
            .codex,
            urgency: .working,
            sessions: [makeSession(
                harness: .codex,
                sessionId: "indep-1",
                state: .working,
                parentSessionId: nil,
                hostBinding: orcaBinding
            )]
        )

        let snapSplit = makeSnapshot(orcaSplitNamedBots: true, harnesses: [orcaHarness, nestedClaude, independentCodex])
        let dSplit = WindowTrackerCore.evaluateDisplay(
            snapshot: snapSplit,
            context: StageDisplayContext(
                displayMode: .follow,
                frontmost: orcaApp,
                runningCandidates: [orcaApp],
                windows: [orcaWin],
                ownPID: 999,
                currentUID: uid,
                primaryScreenHeight: screenHeight,
                activeScreenVisibleFrame: visibleFrame
            )
        )
        #expect(Set(dSplit.visibleEntityIds) == Set(["orca:builder", "codex"]))
        #expect(dSplit.entities.first { $0.entityId == "claude-code" }?.reason == "nested_orca_suppressed")

        // Menu focus on nested child session is suppressed; Orca named bot inherits verified com.stablyai.orca binding.
        let inspector = FakeHostProcessInspector(uid: uid, candidates: [orcaApp], frontmost: orcaApp)
        let aNested = RecordingHostActivator()
        #expect(WindowTrackerCore.focusSession(key: nestedClaude.sessions[0].key, snapshot: snapSplit, inspector: inspector, activator: aNested).failure == .remoteOrNestedSuppressed)
        #expect(aNested.calls.isEmpty)

        let aBot = RecordingHostActivator()
        let botOutcome = WindowTrackerCore.focusTarget(target: .orcaBot(botId: "builder"), snapshot: snapSplit, inspector: inspector, activator: aBot)
        #expect(botOutcome.focused == true)
        #expect(botOutcome.bundleId == "com.stablyai.orca")
        #expect(botOutcome.pid == 100)

        // Merged Orca mode collapses into "orca".
        let snapMerged = makeSnapshot(orcaSplitNamedBots: false, harnesses: [orcaHarness])
        let dMerged = WindowTrackerCore.evaluateDisplay(
            snapshot: snapMerged,
            context: StageDisplayContext(
                displayMode: .follow,
                frontmost: orcaApp,
                runningCandidates: [orcaApp],
                windows: [orcaWin],
                ownPID: 999,
                currentUID: uid,
                primaryScreenHeight: screenHeight,
                activeScreenVisibleFrame: visibleFrame
            )
        )
        #expect(dMerged.visibleEntityIds == ["orca"])
    }

    @Test("Pinned pets, interaction grace, and bottom-strip occlusion behave deterministically")
    func testPinnedInteractionGraceAndOcclusion() {
        let ghostty = makeCandidate(pid: 200, bundleId: "com.mitchellh.ghostty", appName: "Ghostty")
        let ownApp = makeCandidate(pid: 999, bundleId: "com.local.orcapetstage", appName: "PetStage")
        let safari = makeCandidate(pid: 404, bundleId: "com.apple.Safari", appName: "Safari")
        let gWin = makeWindow(pid: 200, ownerName: "Ghostty", bundleId: "com.mitchellh.ghostty", bounds: CGRect(x: 50, y: 50, width: 1000, height: 700))
        let coverWin = makeWindow(pid: 404, ownerName: "Safari", bundleId: "com.apple.Safari", bounds: CGRect(x: 50, y: 600, width: 1000, height: 200))

        let harness = makeHarness(
            .codex,
            urgency: .working,
            sessions: [makeSession(
                harness: .codex,
                sessionId: "g1",
                state: .working,
                hostBinding: HostBinding.fromEvent(hostBundle: "com.mitchellh.ghostty", hostPid: 200, hostStartedAtMs: baseTimeMs)
            )]
        )
        let pinnedIdle = makeHarness(.cursor, urgency: .idle, activity: nil, badgeCount: 0, pinned: true, hidden: false)
        let hiddenActive = makeHarness(.openCode, urgency: .working, hidden: true)
        let snap = makeSnapshot(harnesses: [harness, pinnedIdle, hiddenActive])

        // Bottom strip occluded without interaction -> codex hidden; pinned idle cursor stays visible; hidden opencode stays hidden.
        let occluded = WindowTrackerCore.evaluateDisplay(
            snapshot: snap,
            context: StageDisplayContext(
                displayMode: .follow,
                frontmost: ghostty,
                runningCandidates: [ghostty, ownApp, safari],
                windows: [coverWin, gWin],
                ownPID: 999,
                currentUID: uid,
                primaryScreenHeight: screenHeight,
                activeScreenVisibleFrame: visibleFrame,
                isInteracting: false
            )
        )
        #expect(occluded.visibleEntityIds == ["cursor"])
        #expect(occluded.entities.first { $0.entityId == "codex" }?.reason == "occluded_by_Safari")
        #expect(occluded.entities.first { $0.entityId == "opencode" }?.reason == "hidden")

        // Hover/menu opens ownPID with wasHostFrontmost=true and isInteracting=true -> keeps previous Ghostty without flicker.
        let grace = WindowTrackerCore.evaluateDisplay(
            snapshot: snap,
            context: StageDisplayContext(
                displayMode: .follow,
                frontmost: ownApp,
                runningCandidates: [ghostty, ownApp, safari],
                windows: [coverWin, gWin],
                ownPID: 999,
                currentUID: uid,
                primaryScreenHeight: screenHeight,
                activeScreenVisibleFrame: visibleFrame,
                isInteracting: true,
                wasHostFrontmost: true,
                previousActiveHostPID: 200
            )
        )
        #expect(Set(grace.visibleEntityIds) == Set(["codex", "cursor"]))
        #expect(grace.windowDecision.activeHost == "ghostty")
        #expect(grace.windowDecision.activeHostPID == 200)
    }

    @Test("End-to-end Event v2 host metadata converts cleanly into HostBinding without modifying user HOME")
    func testEventV2HostMetadataIntegrationWithIsolatedHome() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("host-tests-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let event = Event(
            source: .hook,
            harness: .codex,
            eventId: "evt-host-1",
            occurredAtMs: baseTimeMs + 5_000,
            state: .asking,
            sessionId: "sess-1",
            hostBundle: "com.apple.Terminal",
            hostPid: 555,
            hostStartedAt: baseTimeMs
        )
        #expect(event.validate(nowMs: baseTimeMs + 6_000).isEmpty)
        let data = try JSONEncoder().encode(event)
        let fixture = tempHome.appendingPathComponent("event.json")
        try data.write(to: fixture)
        let decoded = try JSONDecoder().decode(Event.self, from: Data(contentsOf: fixture))
        let binding = decoded.hostBinding
        #expect(binding.confidence == .exactPID)
        #expect(binding.bundleId == "com.apple.Terminal")
        #expect(binding.pid == 555)
        #expect(binding.startedAtMs == baseTimeMs)

        let terminal = makeCandidate(
            pid: 555,
            bundleId: "com.apple.Terminal",
            appName: "Terminal",
            executablePath: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal",
            startedAtMs: baseTimeMs
        )
        let activator = RecordingHostActivator()
        let outcome = WindowTrackerCore.focusHost(
            binding: binding,
            inspector: FakeHostProcessInspector(uid: uid, candidates: [terminal]),
            activator: activator
        )
        #expect(outcome.focused == true)
        #expect(outcome.bundleId == "com.apple.Terminal")
        #expect(outcome.pid == 555)
        #expect(activator.calls.count == 1)
    }
}
