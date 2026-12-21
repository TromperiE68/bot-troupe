import CoreGraphics
import Darwin
import Foundation
import Testing
@testable import OrcaPetStageCore

private final class FakeLoginService: LoginServiceProviding {
    var currentStatus: LoginItemStatus
    var registerCalls: Int = 0
    var unregisterCalls: Int = 0
    var openSettingsCalls: Int = 0
    var registerBehavior: () throws -> Void = {}
    var unregisterBehavior: () throws -> Void = {}

    init(status: LoginItemStatus = .notRegistered) {
        self.currentStatus = status
    }

    func register() throws {
        registerCalls += 1
        try registerBehavior()
    }

    func unregister() throws {
        unregisterCalls += 1
        try unregisterBehavior()
    }

    func openSystemSettingsLoginItems() {
        openSettingsCalls += 1
    }
}

@Suite("Menu Bar, Context Menu, Single Instance & Login Core (v0.5.0)")
struct MenuTests {

    // MARK: - Fixtures

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orca-pet-menu-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        return dir
    }

    private func makeDiagnostics() -> DiagnosticsSummary {
        DiagnosticsSummary(
            port: 19882,
            tokenHealth: .ok,
            uptimeSec: 12.0,
            configPathDisplay: "~/.config/orca-pet-stage/config.json",
            petAssetsCount: 0,
            usingProceduralFallback: true
        )
    }

    private func makeConnection(
        state: ConnectionState = .connected,
        hookWrittenAtMs: Int64? = 1_000,
        lastHandshakeAtMs: Int64? = 2_000,
        lastEventAtMs: Int64? = 2_000
    ) -> HarnessConnectionSnapshot {
        HarnessConnectionSnapshot(
            state: state,
            connectionId: state == .notConnected ? nil : "conn_test_1",
            hookWrittenAtMs: hookWrittenAtMs,
            lastHandshakeAtMs: lastHandshakeAtMs,
            lastEventAtMs: lastEventAtMs
        )
    }

    private func makeSession(
        harness: HarnessID,
        sessionId: String,
        state: AgentEventState = .working,
        activity: BotActivityKind? = .coding,
        cwdBasename: String? = "demo-repo",
        occurredAtMs: Int64 = 10_000,
        eventId: String? = nil,
        parentSessionId: String? = nil,
        hostBinding: HostBinding? = HostBinding(
            bundleId: "com.apple.Terminal",
            pid: 4242,
            startedAtMs: 5_000,
            confidence: .exactPID,
            verified: true
        ),
        botNamespace: String? = nil
    ) -> SessionSnapshot {
        SessionSnapshot(
            key: SessionKey(harness: harness, sessionId: sessionId, botNamespace: botNamespace),
            state: state,
            activity: activity,
            cwdBasename: cwdBasename,
            lastEventId: eventId ?? "evt-\(sessionId)",
            occurredAtMs: occurredAtMs,
            parentSessionId: parentSessionId,
            hostBinding: hostBinding
        )
    }

    private func makeHarness(
        _ id: HarnessID,
        detected: Bool = true,
        connection: HarnessConnectionSnapshot? = nil,
        urgency: UrgencyLevel = .idle,
        activity: BotActivityKind? = nil,
        activeSessionCount: Int? = nil,
        badgeCount: Int? = nil,
        sessions: [SessionSnapshot] = [],
        namedBots: [NamedBotSnapshot] = [],
        selectedPetPackId: String? = nil,
        assignedPetName: String = "Pixel Companion",
        pinned: Bool = false,
        hidden: Bool = false,
        anchored: Bool = false,
        peekEdge: PeekEdge = .none,
        hostBinding: HostBinding? = nil
    ) -> HarnessSnapshot {
        let computedActive = activeSessionCount ?? sessions.filter { $0.urgency.isActive }.count
        let computedBadge = badgeCount ?? SessionAggregationPolicy.badgeCount(urgencies: sessions.map(\.urgency))
        return HarnessSnapshot(
            harness: id,
            detected: detected,
            connection: connection ?? makeConnection(),
            urgency: urgency,
            activity: activity,
            activeSessionCount: computedActive,
            badgeCount: computedBadge,
            sessions: sessions,
            namedBots: namedBots,
            selectedPetPackId: selectedPetPackId,
            assignedPetPackId: "procedural-\(id.rawValue)",
            assignedPetName: assignedPetName,
            isProcedural: true,
            pinnedAlwaysVisible: pinned,
            hidden: hidden,
            anchored: anchored,
            peekEdge: peekEdge,
            hostBinding: hostBinding
        )
    }

    private func makeSnapshot(
        runtimeState: StageRuntimeState = .running,
        pausedUntilMs: Int64? = nil,
        language: StageLanguage = .zh,
        harnesses: [HarnessSnapshot],
        orcaSplitNamedBots: Bool = true
    ) -> Snapshot {
        Snapshot(
            generatedAtMs: 100_000,
            runtimeState: runtimeState,
            pausedUntilMs: pausedUntilMs,
            visible: runtimeState == .running,
            visibilityReason: runtimeState.rawValue,
            language: language,
            harnesses: harnesses,
            orcaSplitNamedBots: orcaSplitNamedBots,
            diagnostics: makeDiagnostics()
        )
    }

    private func flattenActions(in entries: [UnifiedMenuEntry]) -> [(id: String, title: String, action: StageAction, isEnabled: Bool, isChecked: Bool, shortcut: MenuKeyShortcut?)] {
        var result: [(String, String, StageAction, Bool, Bool, MenuKeyShortcut?)] = []
        for entry in entries {
            switch entry {
            case .action(let id, let title, let action, let shortcut, let isEnabled, let isChecked, _, _):
                result.append((id, title, action, isEnabled, isChecked, shortcut))
            case .submenu(_, _, _, _, _, let items):
                result.append(contentsOf: flattenActions(in: items))
            case .header, .separator:
                break
            }
        }
        return result
    }

    private func findSubmenu(id: String, in entries: [UnifiedMenuEntry]) -> (title: String, urgency: UrgencyLevel?, badgeText: String?, items: [UnifiedMenuEntry])? {
        for entry in entries {
            if case .submenu(let entryId, let title, let urgency, let badge, _, let items) = entry {
                if entryId == id {
                    return (title, urgency, badge, items)
                }
                if let nested = findSubmenu(id: id, in: items) {
                    return nested
                }
            }
        }
        return nil
    }

    private func rgbaPixels(of image: CGImage) -> [UInt8] {
        let w = image.width
        let h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        bytes.withUnsafeMutableBytes { raw in
            if let ctx = CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        return bytes
    }

    // MARK: - Urgency Sorting & Status Labels

    @Test("Global menu orders harnesses strictly by urgency then recency and shows session counts")
    func testUrgencyOrderingAndSessionCounts() {
        let idle = makeHarness(.openCode, urgency: .idle)
        let done = makeHarness(.geminiCLI, urgency: .done, sessions: [
            makeSession(harness: .geminiCLI, sessionId: "d1", state: .done, occurredAtMs: 20_000)
        ])
        let workingOld = makeHarness(.cursor, urgency: .working, activity: .reading, sessions: [
            makeSession(harness: .cursor, sessionId: "w1", state: .working, activity: .reading, occurredAtMs: 10_000)
        ])
        let workingNew = makeHarness(.codex, urgency: .working, activity: .coding, sessions: [
            makeSession(harness: .codex, sessionId: "c1", state: .working, activity: .coding, occurredAtMs: 30_000),
            makeSession(harness: .codex, sessionId: "c2", state: .working, activity: .running_cmd, occurredAtMs: 25_000)
        ])
        let failed = makeHarness(.deepseekHarness, urgency: .failed, sessions: [
            makeSession(harness: .deepseekHarness, sessionId: "f1", state: .failed, occurredAtMs: 15_000)
        ])
        let asking = makeHarness(.claudeCode, urgency: .asking, activity: .asking, sessions: [
            makeSession(harness: .claudeCode, sessionId: "a1", state: .asking, cwdBasename: "proj-alpha", occurredAtMs: 5_000)
        ])

        let snap = makeSnapshot(
            language: .zh,
            harnesses: [idle, workingOld, done, failed, workingNew, asking]
        )
        let menu = UnifiedMenuModel.buildMenu(snapshot: snap, presentation: .statusBar)
        let submenuIDs = menu.compactMap { entry -> String? in
            if case .submenu(let id, _, _, _, _, _) = entry { return id }
            return nil
        }

        #expect(submenuIDs == [
            "harness:claude-code",
            "harness:deepseek-harness",
            "harness:codex",
            "harness:cursor",
            "harness:gemini-cli",
            "harness:opencode"
        ])

        let askingSub = findSubmenu(id: "harness:claude-code", in: menu)
        #expect(askingSub?.urgency == .asking)
        #expect(askingSub?.title.contains("等你确认") == true)
        #expect(askingSub?.title.contains("proj-alpha") == true)
        #expect(askingSub?.title.contains("1 个会话") == true)

        let codexSub = findSubmenu(id: "harness:codex", in: menu)
        #expect(codexSub?.title.contains("编码中") == true)
        #expect(codexSub?.title.contains("2 个会话") == true)
        #expect(codexSub?.badgeText == "×2")
    }

    @Test("Unverified handshake never displays as connected even if state field says connected")
    func testUnverifiedHandshakeHonesty() {
        let stale = makeHarness(
            .codex,
            connection: HarnessConnectionSnapshot(
                state: .connected,
                connectionId: "conn_new",
                hookWrittenAtMs: 5_000,
                lastHandshakeAtMs: 4_000 // older than hookWrittenAtMs -> unverified!
            ),
            urgency: .idle
        )
        let snap = makeSnapshot(language: .en, harnesses: [stale])
        let menu = UnifiedMenuModel.buildMenu(snapshot: snap, presentation: .statusBar)
        let sub = findSubmenu(id: "harness:codex", in: menu)
        #expect(sub?.title.contains("Awaiting event") == true)
        #expect(sub?.title.contains("Idle") == false)
    }

    // MARK: - Submenu Session Cap (Max 5) + More -> Settings + Host Safety

    @Test("Submenu caps visible sessions at 5 ordered by priority and routes overflow to Settings")
    func testSubmenuMaxFiveSessionsAndOverflow() {
        let sessions: [SessionSnapshot] = [
            makeSession(harness: .codex, sessionId: "s1", state: .working, cwdBasename: "w-old", occurredAtMs: 1_000),
            makeSession(harness: .codex, sessionId: "s2", state: .working, cwdBasename: "w-mid", occurredAtMs: 2_000),
            makeSession(harness: .codex, sessionId: "s3", state: .done, cwdBasename: "d-1", occurredAtMs: 9_000),
            makeSession(harness: .codex, sessionId: "s4", state: .working, cwdBasename: "w-new", occurredAtMs: 5_000),
            makeSession(harness: .codex, sessionId: "s5", state: .failed, cwdBasename: "f-1", occurredAtMs: 3_000),
            makeSession(harness: .codex, sessionId: "s6", state: .asking, cwdBasename: "a-1", occurredAtMs: 100),
            makeSession(harness: .codex, sessionId: "s7", state: .working, cwdBasename: "w-newest", occurredAtMs: 8_000)
        ]
        let codex = makeHarness(.codex, urgency: .asking, sessions: sessions)
        let snap = makeSnapshot(language: .zh, harnesses: [codex])
        let options = MenuBuildOptions(maxSessionsPerSubmenu: 99) // must clamp strictly to 5
        let menu = UnifiedMenuModel.buildMenu(snapshot: snap, presentation: .statusBar, options: options)
        let sub = findSubmenu(id: "harness:codex", in: menu)
        #expect(sub != nil)

        let sessionItems = (sub?.items ?? []).compactMap { entry -> (String, StageAction)? in
            if case .action(_, let title, let action, _, _, _, _, _) = entry,
               case .focusSession = action {
                return (title, action)
            }
            return nil
        }
        #expect(sessionItems.count == 5)
        // Expected priority order: asking (s6), failed (s5), working (s7, s4, s2)
        let keys = sessionItems.compactMap { pair -> String? in
            if case .focusSession(let key) = pair.1 { return key.sessionId }
            return nil
        }
        #expect(keys == ["s6", "s5", "s7", "s4", "s2"])

        let moreItem = (sub?.items ?? []).first { entry in
            if case .action(let id, _, _, _, _, _, _, _) = entry {
                return id.hasPrefix("more-sessions:")
            }
            return false
        }
        if case .action(_, let title, let action, _, let enabled, _, _, _) = moreItem {
            #expect(title.contains("还有 2 个会话"))
            #expect(enabled == true)
            #expect(action == .openSettings(tab: .pets, focusHarness: .codex))
        } else {
            Issue.record("Expected overflow more-sessions action routing to Settings")
        }

        // Exact 5 sessions should NOT emit overflow entry.
        let fiveOnly = makeHarness(.codex, urgency: .asking, sessions: Array(sessions.prefix(5)))
        let fiveMenu = UnifiedMenuModel.buildMenu(
            snapshot: makeSnapshot(language: .en, harnesses: [fiveOnly]),
            presentation: .statusBar
        )
        let fiveSub = findSubmenu(id: "harness:codex", in: fiveMenu)
        let hasMore = (fiveSub?.items ?? []).contains { entry in
            if case .action(let id, _, _, _, _, _, _, _) = entry { return id.hasPrefix("more-sessions:") }
            return false
        }
        #expect(!hasMore)
    }

    @Test("Submenu sanitizes dangerous basenames and disables unbound or nested sessions without guessing Orca")
    func testSanitizationAndNoOrcaFallback() {
        let orcaParent = makeSession(
            harness: .orca,
            sessionId: "orca-parent-1",
            state: .working,
            hostBinding: HostBinding(bundleId: "com.stablyai.orca", pid: 900, startedAtMs: 1_000, confidence: .exactPID, verified: true)
        )
        let orca = makeHarness(
            .orca,
            urgency: .working,
            sessions: [orcaParent],
            hostBinding: HostBinding(bundleId: "com.stablyai.orca", pid: 900, startedAtMs: 1_000, confidence: .exactPID, verified: true)
        )

        let dangerousSession = makeSession(
            harness: .claudeCode,
            sessionId: "bad-dir",
            state: .asking,
            cwdBasename: "/Users/alice/secret\u{202E}repo",
            hostBinding: .unbound
        )
        let nestedSession = makeSession(
            harness: .claudeCode,
            sessionId: "nested-child",
            state: .working,
            cwdBasename: "child-proj",
            parentSessionId: "orca-parent-1",
            hostBinding: HostBinding(bundleId: "com.apple.Terminal", pid: 777, startedAtMs: 1_000, confidence: .exactPID, verified: true)
        )
        let claude = makeHarness(.claudeCode, urgency: .asking, sessions: [dangerousSession, nestedSession])
        let snap = makeSnapshot(language: .en, harnesses: [orca, claude])

        let menu = UnifiedMenuModel.buildMenu(snapshot: snap, presentation: .statusBar)
        let claudeSub = findSubmenu(id: "harness:claude-code", in: menu)
        let allActions = flattenActions(in: claudeSub?.items ?? [])

        // No raw path or bidi control character anywhere.
        for item in allActions {
            #expect(!item.title.contains("/Users/"))
            #expect(!item.title.contains("\u{202E}"))
        }

        let badItem = allActions.first { $0.id.contains("bad-dir") }
        #expect(badItem?.isEnabled == false)
        #expect(badItem?.title.contains("Unrecognized terminal") == true)

        let nestedItem = allActions.first { $0.id.contains("nested-child") }
        #expect(nestedItem?.isEnabled == false)
        #expect(nestedItem?.title.contains("Managed by Orca") == true)

        // Winning session is dangerousSession (asking, unbound) -> Jump to App must be disabled with nil binding, NEVER Orca!
        let jumpItem = allActions.first { $0.id == "focus-host:claude-code" }
        #expect(jumpItem?.isEnabled == false)
        #expect(jumpItem?.action == .focusHost(target: .harness(.claudeCode), binding: nil))
    }

    // MARK: - Skin, Pin, Hide/Show Reversible, Jump, Disconnect & Connect

    @Test("Target submenu exposes skin, pin, unpeek, free roam, hide/show reversal, jump, disconnect and never guesses models")
    func testTargetControlsAndReversibleEntries() {
        let host = HostBinding(
            bundleId: "com.mitchellh.ghostty",
            pid: 555,
            startedAtMs: 2_000,
            confidence: .exactPID,
            verified: true
        )
        let codex = makeHarness(
            .codex,
            urgency: .working,
            sessions: [makeSession(harness: .codex, sessionId: "s1", hostBinding: host)],
            selectedPetPackId: "pack-amber",
            assignedPetName: "Amber Cub",
            pinned: true,
            hidden: true,
            anchored: true,
            peekEdge: .right
        )
        let unconnected = makeHarness(
            .antigravity,
            detected: true,
            connection: makeConnection(state: .notConnected, hookWrittenAtMs: nil, lastHandshakeAtMs: nil, lastEventAtMs: nil)
        )
        let snap = makeSnapshot(language: .zh, harnesses: [codex, unconnected])
        let options = MenuBuildOptions(
            skinsByTarget: [
                .harness(.codex): [
                    MenuSkinChoice(id: "pack-amber", title: "Amber Cub", isSelected: true, isPreinstalled: true),
                    MenuSkinChoice(id: "pack-amber", title: "Duplicate", isSelected: false),
                    MenuSkinChoice(id: "pack-moss", title: "Moss Fox", isSelected: false)
                ]
            ]
        )

        let globalMenu = UnifiedMenuModel.buildMenu(snapshot: snap, presentation: .statusBar, options: options)
        // Hidden harness stays visible in global status bar menu for one-click unhide!
        let codexSub = findSubmenu(id: "harness:codex", in: globalMenu)
        #expect(codexSub != nil)

        let actions = flattenActions(in: codexSub?.items ?? [])
        #expect(actions.contains { $0.action == .unpeek(target: .harness(.codex)) })
        #expect(actions.contains { $0.action == .freeRoam(target: .harness(.codex)) })
        #expect(actions.contains { $0.action == .setPinnedAlwaysVisible(target: .harness(.codex), pinned: false) && $0.isChecked })
        #expect(actions.contains { $0.action == .setHidden(target: .harness(.codex), hidden: false) && $0.title == "显示这只" })
        #expect(actions.contains { $0.action == .focusHost(target: .harness(.codex), binding: host) && $0.isEnabled })
        #expect(actions.contains { $0.action == .disconnectHarness(harness: .codex) })

        // Skin submenu has Auto (with actual assigned name), deduplicated choices, and Built-in Pixel.
        let skinSub = findSubmenu(id: "skins:codex", in: codexSub?.items ?? [])
        let skinActions = flattenActions(in: skinSub?.items ?? [])
        #expect(skinActions.count == 4)
        #expect(skinActions.contains { $0.action == .selectSkin(target: .harness(.codex), packId: nil) && $0.title.contains("Amber Cub") && !$0.isChecked })
        #expect(skinActions.contains { $0.action == .selectSkin(target: .harness(.codex), packId: "pack-amber") && $0.isChecked })
        #expect(skinActions.contains { $0.action == .selectSkin(target: .harness(.codex), packId: "pack-moss") })
        #expect(skinActions.contains { $0.action == .selectSkin(target: .harness(.codex), packId: UnifiedMenuModel.proceduralPackId) })

        // Detected unconnected tool appears in top-level menu as "＋ 接入 …".
        let topActions = globalMenu.compactMap { entry -> (String, StageAction)? in
            if case .action(_, let title, let action, _, _, _, _, _) = entry { return (title, action) }
            return nil
        }
        #expect(topActions.contains { $0.1 == .connectHarness(harness: .antigravity) && $0.0.contains("接入 Antigravity") })

        // Never leak unrelated LLM model names guessed from tool names.
        for all in flattenActions(in: globalMenu) {
            let lower = all.title.lowercased()
            #expect(!lower.contains("gpt-"))
            #expect(!lower.contains("sonnet"))
            #expect(!lower.contains("opus"))
            #expect(!lower.contains("deepseek-r"))
            #expect(!lower.contains("gemini-2"))
        }
    }

    // MARK: - Shared Model: Global vs Right-Click, Pause Still Configurable, Orca Isolation

    @Test("Right-click context menu reuses target model and global footer with Settings ⌘, and Quit ⌘Q")
    func testContextMenuReuseAndPausedSettingsAccess() {
        let orcaHost = HostBinding(bundleId: "com.stablyai.orca", pid: 888, startedAtMs: 1_000, confidence: .exactPID, verified: true)
        let helperBot = NamedBotSnapshot(
            botId: "helper-bot",
            displayName: "Helper Bot",
            accentColorHex: "#6C9BD2",
            urgency: .asking,
            badgeCount: 1,
            sessions: [makeSession(harness: .orca, sessionId: "ob1", state: .asking, cwdBasename: "app", hostBinding: nil, botNamespace: "helper-bot")],
            assignedPetPackId: "procedural-helper",
            assignedPetName: "Helper Pixel",
            isProcedural: true,
            hidden: false
        )
        let hiddenBot = NamedBotSnapshot(
            botId: "quiet-bot",
            displayName: "Quiet Bot",
            accentColorHex: "#68AD7D",
            urgency: .idle,
            badgeCount: 0,
            sessions: [],
            assignedPetPackId: "procedural-quiet",
            assignedPetName: "Quiet Pixel",
            isProcedural: true,
            hidden: true
        )
        let orca = makeHarness(
            .orca,
            urgency: .asking,
            namedBots: [hiddenBot, helperBot],
            hostBinding: orcaHost
        )
        let snap = makeSnapshot(
            runtimeState: .paused,
            pausedUntilMs: 100_000 + 42 * 60 * 1_000,
            language: .zh,
            harnesses: [orca],
            orcaSplitNamedBots: true
        )
        let options = MenuBuildOptions(pinnedOrcaBots: ["helper-bot"], nowMs: 100_000)

        // Global menu keeps Orca named bots strictly inside Orca's submenu.
        let globalMenu = UnifiedMenuModel.buildMenu(snapshot: snap, presentation: .statusBar, options: options)
        let topLevelSubmenus = globalMenu.compactMap { entry -> String? in
            if case .submenu(let id, _, _, _, _, _) = entry { return id }
            return nil
        }
        #expect(topLevelSubmenus == ["harness:orca"])

        let globalActions = flattenActions(in: globalMenu)
        #expect(globalActions.contains { $0.action == .resume && $0.title.contains("42 分钟") })
        #expect(globalActions.contains { $0.action == .recallAllPets && $0.title.contains("1 只隐藏") })
        #expect(globalActions.contains { $0.action == .openSettings(tab: .pets, focusHarness: nil) && $0.shortcut == .settings && $0.isEnabled })
        #expect(globalActions.contains { $0.action == .quit && $0.shortcut == .quit && $0.isEnabled })

        // Right-clicking the split Orca bot expands its controls at top level + shared footer.
        let botContext = UnifiedMenuModel.buildMenu(
            snapshot: snap,
            presentation: .contextMenu(target: .orcaBot(botId: "helper-bot")),
            options: options
        )
        let botActions = flattenActions(in: botContext)
        // Session inherits verified com.stablyai.orca parent binding!
        #expect(botActions.contains {
            if case .focusSession(let key) = $0.action {
                return key.sessionId == "ob1" && $0.isEnabled
            }
            return false
        })
        #expect(botActions.contains { $0.action == .setPinnedAlwaysVisible(target: .orcaBot(botId: "helper-bot"), pinned: false) && $0.isChecked })
        #expect(botActions.contains { $0.action == .setHidden(target: .orcaBot(botId: "helper-bot"), hidden: true) })
        #expect(botActions.contains { $0.action == .resume })
        #expect(botActions.contains { $0.action == .recallAllPets })
        #expect(botActions.contains { $0.action == .openSettings(tab: .pets, focusHarness: .orca) && $0.shortcut == .settings && $0.isEnabled })
        #expect(botActions.contains { $0.action == .quit && $0.shortcut == .quit && $0.isEnabled })

        // Merged mode collapses named bots out of Orca's submenu and offers Split toggle.
        let mergedSnap = makeSnapshot(language: .en, harnesses: [orca], orcaSplitNamedBots: false)
        let mergedMenu = UnifiedMenuModel.buildMenu(snapshot: mergedSnap, presentation: .statusBar)
        let orcaSubMerged = findSubmenu(id: "harness:orca", in: mergedMenu)
        #expect(findSubmenu(id: "orca-bot:helper-bot", in: orcaSubMerged?.items ?? []) == nil)
        #expect(flattenActions(in: orcaSubMerged?.items ?? []).contains { $0.action == .setOrcaSplitNamedBots(split: true) })
    }

    @Test("Running menu offers Pause 1 Hour and right-click on onboarding guide avoids persistent hide")
    func testRunningPauseAndGuideContextMenu() {
        let snap = makeSnapshot(language: .en, harnesses: [])
        let global = UnifiedMenuModel.buildMenu(snapshot: snap, presentation: .statusBar)
        let globalActions = flattenActions(in: global)
        #expect(globalActions.contains { $0.action == .pause(durationSec: 3600.0) && $0.title == "Pause for 1 Hour" })
        #expect(globalActions.contains { $0.action == .recallAllPets })
        #expect(globalActions.contains { $0.action == .openSettings(tab: .pets, focusHarness: nil) && $0.shortcut == .settings })
        #expect(globalActions.contains { $0.action == .quit && $0.shortcut == .quit })

        let guideMenu = UnifiedMenuModel.buildMenu(
            snapshot: snap,
            presentation: .contextMenu(target: .orcaBot(botId: BotRegistry.onboardingGuideProfileId))
        )
        let guideActions = flattenActions(in: guideMenu)
        #expect(!guideActions.contains { if case .setHidden = $0.action { return true }; return false })
        #expect(guideActions.contains { $0.action == .openSettings(tab: .pets, focusHarness: .orca) })
    }

    // MARK: - Status Bar Icon Pixels & Accessibility

    @Test("StatusMenuIconRenderer renders monochrome normal, amber exclamation asking, and paused variants")
    func testStatusBarIconRenderingAndAccessibility() throws {
        let normalImg = try #require(StatusMenuIconRenderer.renderCGImage(state: .normal, isDark: false))
        let askingLight = try #require(StatusMenuIconRenderer.renderCGImage(state: .asking, isDark: false))
        let askingDark = try #require(StatusMenuIconRenderer.renderCGImage(state: .asking, isDark: true))
        let pausedImg = try #require(StatusMenuIconRenderer.renderCGImage(state: .paused, isDark: false))

        #expect(normalImg.width == 32 && normalImg.height == 32)
        #expect(askingLight.width == 32 && askingLight.height == 32)
        #expect(askingDark.width == 32 && askingDark.height == 32)
        #expect(pausedImg.width == 32 && pausedImg.height == 32)

        let normalPx = rgbaPixels(of: normalImg)
        let askingLightPx = rgbaPixels(of: askingLight)
        let askingDarkPx = rgbaPixels(of: askingDark)
        let pausedPx = rgbaPixels(of: pausedImg)

        #expect(normalPx != askingLightPx)
        #expect(normalPx != pausedPx)

        // Normal pixels are strictly monochrome (R == G == B for opaque pixels).
        var normalOpaque = 0
        for i in stride(from: 0, to: normalPx.count, by: 4) where normalPx[i + 3] > 0 {
            normalOpaque += 1
            #expect(normalPx[i] == normalPx[i + 1] && normalPx[i + 1] == normalPx[i + 2])
        }
        #expect(normalOpaque > 100)

        // Asking top-right quadrant must carry amber badge pixels AND high-contrast dark `!` ink pixels.
        func checkAskingTopRight(_ px: [UInt8]) {
            var amberCount = 0
            var darkBangInkCount = 0
            for yTop in 0..<18 {
                for x in 20..<32 {
                    let idx = (yTop * 32 + x) * 4
                    let r = px[idx], g = px[idx + 1], b = px[idx + 2], a = px[idx + 3]
                    if a == 255 && r >= 200 && g >= 110 && g < r && b < 80 {
                        amberCount += 1
                    }
                    if a == 255 && r <= 60 && g <= 40 && b <= 20 {
                        darkBangInkCount += 1
                    }
                }
            }
            #expect(amberCount > 40)
            #expect(darkBangInkCount >= 32)
        }
        checkAskingTopRight(askingLightPx)
        checkAskingTopRight(askingDarkPx)

        // Summary accessibility includes asking count & sanitized harness name.
        let askingHarness = makeHarness(
            .claudeCode,
            urgency: .asking,
            sessions: [makeSession(harness: .claudeCode, sessionId: "a1", state: .asking)]
        )
        let summaryZh = UnifiedMenuModel.buildStatusItemSummary(snapshot: makeSnapshot(language: .zh, harnesses: [askingHarness]))
        #expect(summaryZh.iconState == .asking)
        #expect(summaryZh.badgeText == "!")
        #expect(summaryZh.askingSessionCount == 1)
        #expect(summaryZh.accessibilityLabel.contains("Stage"))
        #expect(summaryZh.accessibilityLabel.contains("1 个会话等你确认"))
        #expect(summaryZh.accessibilityLabel.contains("Claude Code"))

        let pausedSummary = UnifiedMenuModel.buildStatusItemSummary(
            snapshot: makeSnapshot(runtimeState: .paused, pausedUntilMs: 220_000, language: .en, harnesses: [askingHarness]),
            nowMs: 100_000
        )
        #expect(pausedSummary.iconState == .paused)
        #expect(pausedSummary.isPaused == true)
        #expect(pausedSummary.accessibilityLabel.contains("Stage"))
        #expect(pausedSummary.accessibilityLabel.contains("Paused"))
        #expect(pausedSummary.accessibilityLabel.contains("2m"))
    }

    // MARK: - Single Instance Lock & Reopen Coordinator

    @Test("SingleInstanceLock prevents duplicate instances, preserves inode, and rejects symlinks/hardlinks/world-writable dirs")
    func testSingleInstanceLockSecurityAndLifecycle() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let lockURL = dir.appendingPathComponent("instance.lock")
        let first = SingleInstanceLock(lockURL: lockURL)
        #expect(first.acquire() == .acquired)
        #expect(first.isHeld)

        let attrsBefore = try FileManager.default.attributesOfItem(atPath: lockURL.path)
        let inodeBefore = (attrsBefore[.systemFileNumber] as? NSNumber)?.uint64Value
        let modeBefore = (attrsBefore[.posixPermissions] as? NSNumber)?.uint16Value
        #expect(modeBefore == 0o600)

        let second = SingleInstanceLock(lockURL: lockURL)
        #expect(second.acquire() == .alreadyRunning(existingPID: Darwin.getpid()))
        #expect(!second.isHeld)

        first.release()
        #expect(!first.isHeld)
        #expect(FileManager.default.fileExists(atPath: lockURL.path))

        let third = SingleInstanceLock(lockURL: lockURL)
        #expect(third.acquire() == .acquired)
        let attrsAfter = try FileManager.default.attributesOfItem(atPath: lockURL.path)
        let inodeAfter = (attrsAfter[.systemFileNumber] as? NSNumber)?.uint64Value
        #expect(inodeBefore == inodeAfter)
        third.release()

        // Symlink lock file rejected.
        let realTarget = dir.appendingPathComponent("real-file")
        FileManager.default.createFile(atPath: realTarget.path, contents: Data())
        let symLock = dir.appendingPathComponent("sym.lock")
        try FileManager.default.createSymbolicLink(at: symLock, withDestinationURL: realTarget)
        if case .failed = SingleInstanceLock(lockURL: symLock).acquire() {
            // expected
        } else {
            Issue.record("Symlink lock file must fail closed")
        }

        // Symlink parent dir rejected.
        let realSub = dir.appendingPathComponent("real-sub", isDirectory: true)
        try FileManager.default.createDirectory(at: realSub, withIntermediateDirectories: true, attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])
        let symSub = dir.appendingPathComponent("sym-sub", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symSub, withDestinationURL: realSub)
        if case .failed = SingleInstanceLock(lockURL: symSub.appendingPathComponent("instance.lock")).acquire() {
            // expected
        } else {
            Issue.record("Symlink parent directory must fail closed")
        }

        // Hardlink lock file rejected.
        let hardA = dir.appendingPathComponent("hard-a.lock")
        let hardB = dir.appendingPathComponent("hard-b.lock")
        FileManager.default.createFile(atPath: hardA.path, contents: Data(), attributes: [.posixPermissions: NSNumber(value: Int16(0o600))])
        try FileManager.default.linkItem(at: hardA, to: hardB)
        if case .failed = SingleInstanceLock(lockURL: hardA).acquire() {
            // expected
        } else {
            Issue.record("Hardlinked lock file must fail closed")
        }

        // Group/world-writable parent directory rejected.
        let worldDir = dir.appendingPathComponent("world-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: worldDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o777))], ofItemAtPath: worldDir.path)
        if case .failed = SingleInstanceLock(lockURL: worldDir.appendingPathComponent("instance.lock")).acquire() {
            // expected
        } else {
            Issue.record("World-writable parent directory must fail closed")
        }

        // Override env and fake HOME resolution.
        let overrideURL = SingleInstanceLock.defaultLockURL(
            environment: ["ORCA_PET_STAGE_LOCK_PATH": lockURL.path],
            homeDirectory: dir
        )
        #expect(overrideURL == lockURL.standardizedFileURL)
        let homeURL = SingleInstanceLock.defaultLockURL(environment: ["HOME": dir.path])
        #expect(homeURL == dir.appendingPathComponent(".local/share/orca-pet-stage/instance.lock").standardizedFileURL)
    }

    @Test("AppReopenSignal and AppLifecycleCoordinator handle close-hides, reopen-focuses, paused config, and clean exit")
    func testReopenSignalAndLifecycleCoordinator() throws {
        let name = AppReopenSignal.notificationName(bundleIdentifier: "com.example.pet/app", uid: 501)
        #expect(name == "com.example.pet_app.reopen-settings.501")

        #expect(AppReopenSignal.parseSettingsURL(try #require(URL(string: "orcapet://settings"))) == .pets)
        #expect(AppReopenSignal.parseSettingsURL(try #require(URL(string: "orcapet://settings?tab=behavior"))) == .behavior)
        #expect(AppReopenSignal.parseSettingsURL(try #require(URL(string: "orcapet://settings?tab=advanced"))) == .advanced)
        #expect(AppReopenSignal.parseSettingsURL(try #require(URL(string: "orcapet://settings?tab=unknown"))) == nil)
        #expect(AppReopenSignal.parseSettingsURL(try #require(URL(string: "orcapet://settings/extra"))) == nil)
        #expect(AppReopenSignal.parseSettingsURL(try #require(URL(string: "https://settings"))) == nil)

        // Second-instance reopen signaling suppresses launchd/background launches unless explicitly opening Settings.
        let launchdSilent = AppReopenSignal.resolveReopenIntent(
            arguments: ["/Applications/OrcaPetStage.app/Contents/MacOS/OrcaPetStage"],
            environment: ["XPC_SERVICE_NAME": "com.local.orca-pet-stage"]
        )
        #expect(launchdSilent == .init(shouldSignalRunningInstance: false, isExplicit: false, tab: nil))
        #expect(AppReopenSignal.shouldPostReopenSignal(
            arguments: ["/Applications/OrcaPetStage.app/Contents/MacOS/OrcaPetStage"],
            environment: ["ORCA_PET_STAGE_LAUNCH_AGENT": "1"]
        ) == false)

        // Interactive launches (missing/empty/"0"/Finder "application.*" XPC_SERVICE_NAME) signal non-explicit reopen.
        let finderIntent = AppReopenSignal.resolveReopenIntent(
            arguments: ["/Applications/OrcaPetStage.app/Contents/MacOS/OrcaPetStage"],
            environment: ["XPC_SERVICE_NAME": "application.io.github.example.12345"]
        )
        #expect(finderIntent == .init(shouldSignalRunningInstance: true, isExplicit: false, tab: nil))
        #expect(AppReopenSignal.resolveReopenIntent(
            arguments: ["OrcaPetStage"],
            environment: [:]
        ) == .init(shouldSignalRunningInstance: true, isExplicit: false, tab: nil))
        #expect(AppReopenSignal.resolveReopenIntent(
            arguments: ["OrcaPetStage"],
            environment: ["XPC_SERVICE_NAME": "0"]
        ) == .init(shouldSignalRunningInstance: true, isExplicit: false, tab: nil))

        // Explicit --open-settings or valid orcapet://settings URL overrides background suppression.
        #expect(AppReopenSignal.resolveReopenIntent(
            arguments: ["OrcaPetStage", "--open-settings"],
            environment: ["XPC_SERVICE_NAME": "com.local.orca-pet-stage"]
        ) == .init(shouldSignalRunningInstance: true, isExplicit: true, tab: nil))
        #expect(AppReopenSignal.resolveReopenIntent(
            arguments: ["OrcaPetStage", "orcapet://settings?tab=behavior"],
            environment: ["XPC_SERVICE_NAME": "com.local.orca-pet-stage"]
        ) == .init(shouldSignalRunningInstance: true, isExplicit: true, tab: .behavior))
        #expect(AppReopenSignal.resolveReopenIntent(
            arguments: ["OrcaPetStage", "orcapet://settings?tab=unknown"],
            environment: ["XPC_SERVICE_NAME": "com.local.orca-pet-stage"]
        ) == .init(shouldSignalRunningInstance: false, isExplicit: false, tab: nil))

        var nowSec: TimeInterval = 100.0
        var shown: [(SettingsTab, HarnessID?)] = []
        var hiddenCount = 0
        var activateCount = 0
        let coord = AppLifecycleCoordinator(
            startupGracePeriodSec: 5.0,
            now: { nowSec },
            onShowSettings: { tab, harness in shown.append((tab, harness)) },
            onHideSettings: { hiddenCount += 1 },
            onActivateApp: { activateCount += 1 }
        )

        #expect(coord.shouldTerminateAfterLastWindowClosed() == false)
        #expect(coord.isWithinStartupGracePeriod == true)

        // Within startup grace period (0..5s), non-explicit duplicate launches or reopens must NOT pop Settings.
        #expect(coord.handleSecondInstanceNotification() == false)
        #expect(coord.handleReopen(hasVisibleWindows: false, isInteractiveReopen: false) == false)
        nowSec = 104.9
        #expect(coord.handleSecondInstanceNotification(isExplicit: false) == false)
        #expect(shown.isEmpty)
        #expect(activateCount == 0)

        // Explicit open intents (Settings action, orcapet://settings URL, explicit flag, interactive reopen) bypass grace period.
        #expect(coord.handleOpenURL(try #require(URL(string: "orcapet://settings?tab=advanced"))) == true)
        #expect(coord.isSettingsWindowVisible == true)
        #expect(shown.last?.0 == .advanced)
        #expect(activateCount == 1)

        #expect(coord.handleOpenURL(try #require(URL(string: "orcapet://settings?tab=invalid"))) == false)
        #expect(shown.count == 1)

        #expect(coord.handleSecondInstanceNotification(isExplicit: true, tab: .behavior) == true)
        #expect(shown.last?.0 == .behavior)
        #expect(activateCount == 2)

        coord.handleOpenSettings(tab: .behavior, focusHarness: nil)
        #expect(coord.isSettingsWindowVisible == true)
        #expect(activateCount == 3)

        // Closing only hides window.
        #expect(coord.handleSettingsWindowShouldClose() == false)
        #expect(hiddenCount == 1)
        #expect(coord.isSettingsWindowVisible == false)

        // After startup grace period (>= 5s), user double-click reopen while paused focuses Settings on last tab.
        nowSec = 105.0
        #expect(coord.isWithinStartupGracePeriod == false)
        coord.handleRuntimeStateChanged(.paused)
        #expect(coord.handleReopen(hasVisibleWindows: false, isInteractiveReopen: false) == true)
        #expect(coord.isSettingsWindowVisible == true)
        #expect(shown.last?.0 == .behavior)

        // Second-instance handoff (including Finder application.* intent) opens after the 5s startup grace period even when disabled.
        coord.handleRuntimeStateChanged(.disabled)
        #expect(coord.handleSecondInstanceNotification(isExplicit: finderIntent.isExplicit, tab: finderIntent.tab) == true)
        #expect(shown.count == 5)
        #expect(activateCount == 5)

        // Quit allows window close and blocks new opens / reopens / URLs.
        coord.prepareForQuit()
        #expect(coord.handleSettingsWindowShouldClose() == true)
        coord.handleOpenSettings(tab: .pets, focusHarness: nil)
        #expect(coord.handleOpenURL(try #require(URL(string: "orcapet://settings"))) == false)
        #expect(coord.handleSecondInstanceNotification(isExplicit: true, tab: .pets) == false)
        #expect(shown.count == 5)
    }

    // MARK: - Launch at Login Core (Fake Service Only — Zero Real SMAppService Calls)

    @Test("LoginControllerCore follows real OS status, approval gates, bundle/LaunchAgent checks, and quit no-op")
    func testLoginControllerCoreStateMachine() {
        var mainThreadChecks = 0
        let fake = FakeLoginService(status: .notRegistered)
        let core = LoginControllerCore(
            service: fake,
            isAppBundle: true,
            isManagedByLaunchAgent: false,
            assertMainThread: { mainThreadChecks += 1 }
        )

        var observed: [LoginItemSnapshot] = []
        core.onChange = { observed.append($0) }

        // Enable transitions into requiresApproval -> must NOT claim enabled!
        fake.registerBehavior = { fake.currentStatus = .requiresApproval }
        let approvalRes = core.setEnabled(true)
        #expect(approvalRes.succeeded == false)
        #expect(approvalRes.snapshot.status == .requiresApproval)
        #expect(approvalRes.snapshot.isEnabled == false)
        #expect(approvalRes.snapshot.needsUserApproval == true)
        #expect(fake.registerCalls == 1)

        // User approves in System Settings -> refresh picks up real enabled state and clears error.
        fake.currentStatus = .enabled
        let refreshed = core.refresh()
        #expect(refreshed.isEnabled == true)
        #expect(refreshed.lastError == nil)

        // Quit must never call register() or unregister().
        core.prepareForQuit()
        #expect(fake.registerCalls == 1)
        #expect(fake.unregisterCalls == 0)

        // Disable unregisters cleanly and returns real state.
        fake.unregisterBehavior = { fake.currentStatus = .notRegistered }
        let disableRes = core.setEnabled(false)
        #expect(disableRes.succeeded == true)
        #expect(disableRes.snapshot.isEnabled == false)
        #expect(fake.unregisterCalls == 1)

        // Idempotent disable when already not registered.
        let idempotentRes = core.setEnabled(false)
        #expect(idempotentRes.succeeded == true)
        #expect(fake.unregisterCalls == 1)

        // Register permission error re-reads live status and maps cleanly.
        fake.registerBehavior = {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        }
        let deniedRes = core.setEnabled(true)
        #expect(deniedRes.succeeded == false)
        #expect(deniedRes.snapshot.isEnabled == false)
        if case .permissionDenied = deniedRes.snapshot.lastError {
            // expected
        } else {
            Issue.record("Expected permissionDenied error")
        }

        // Open System Settings delegates to service.
        core.openSystemSettingsLoginItems()
        #expect(fake.openSettingsCalls == 1)
        #expect(mainThreadChecks >= 6)
        #expect(observed.count >= 5)

        // Non-.app bundle refuses registration without touching service.
        let cliFake = FakeLoginService(status: .notRegistered)
        let cliCore = LoginControllerCore(service: cliFake, isAppBundle: false)
        let cliRes = cliCore.setEnabled(true)
        #expect(cliRes.succeeded == false)
        #expect(cliRes.snapshot.lastError == .requiresAppBundle)
        #expect(cliRes.snapshot.canToggle == false)
        #expect(cliFake.registerCalls == 0)

        // LaunchAgent-managed instance refuses duplicate enable, while allowing unregister cleanup if enabled.
        let agentFake = FakeLoginService(status: .notRegistered)
        let agentCore = LoginControllerCore(service: agentFake, isAppBundle: true, isManagedByLaunchAgent: true)
        let dupEnable = agentCore.setEnabled(true)
        #expect(dupEnable.succeeded == false)
        #expect(dupEnable.snapshot.lastError == .managedByLaunchAgent)
        #expect(agentFake.registerCalls == 0)

        agentFake.currentStatus = .enabled
        agentFake.unregisterBehavior = { agentFake.currentStatus = .notRegistered }
        #expect(agentCore.snapshot.canToggle == true)
        #expect(agentCore.setEnabled(false).succeeded == true)
        #expect(agentFake.unregisterCalls == 1)

        // Environment detection honors ORCA_PET_STAGE_LAUNCH_AGENT_RUN_AT_LOAD before legacy XPC_SERVICE_NAME fallback.
        let kickstartEnv = [
            "XPC_SERVICE_NAME": "com.local.orca-pet-stage",
            "ORCA_PET_STAGE_LAUNCH_AGENT_RUN_AT_LOAD": "0"
        ]
        #expect(LoginItemEnvironment.isManagedByLaunchAgent(environment: kickstartEnv) == false)
        let kickstartCore = LoginControllerCore(
            service: FakeLoginService(status: .notRegistered),
            isAppBundle: true,
            isManagedByLaunchAgent: LoginItemEnvironment.isManagedByLaunchAgent(environment: kickstartEnv)
        )
        #expect(kickstartCore.snapshot.canToggle == true)

        #expect(LoginItemEnvironment.isManagedByLaunchAgent(environment: [
            "ORCA_PET_STAGE_LAUNCH_AGENT_RUN_AT_LOAD": "1"
        ]) == true)
        #expect(LoginItemEnvironment.isManagedByLaunchAgent(environment: [
            "ORCA_PET_STAGE_LAUNCH_AGENT": "1",
            "ORCA_PET_STAGE_LAUNCH_AGENT_RUN_AT_LOAD": "0"
        ]) == true)
        #expect(LoginItemEnvironment.isManagedByLaunchAgent(environment: [
            "XPC_SERVICE_NAME": "application.com.example.pet.1234"
        ]) == false)
        #expect(LoginItemEnvironment.isManagedByLaunchAgent(environment: [
            "ORCA_PET_STAGE_LAUNCH_AGENT": "1"
        ]) == true)
        #expect(LoginItemEnvironment.isManagedByLaunchAgent(environment: [
            "XPC_SERVICE_NAME": "com.local.orca-pet-stage"
        ]) == true)
    }

    @Test("v1.1 menu wording uses clear Reset Position and Always Stay on Desktop labels in zh and en")
    func testV11ClearMenuWording() {
        let anchoredHarness = makeHarness(
            .codex,
            urgency: .working,
            sessions: [makeSession(harness: .codex, sessionId: "s1", state: .working)],
            pinned: false,
            anchored: true
        )
        let pinnedHarness = makeHarness(
            .codex,
            urgency: .idle,
            sessions: [],
            pinned: true,
            anchored: false
        )
        let zhAnchoredSnap = makeSnapshot(language: .zh, harnesses: [anchoredHarness])
        let zhAnchoredActions = flattenActions(in: UnifiedMenuModel.buildMenu(
            snapshot: zhAnchoredSnap,
            presentation: .contextMenu(target: .harness(.codex))
        ))
        #expect(zhAnchoredActions.contains { $0.title == "恢复默认位置" })
        #expect(zhAnchoredActions.contains { $0.title == "空闲时常驻桌面" })

        let enPinnedSnap = makeSnapshot(language: .en, harnesses: [pinnedHarness])
        let enPinnedActions = flattenActions(in: UnifiedMenuModel.buildMenu(
            snapshot: enPinnedSnap,
            presentation: .contextMenu(target: .harness(.codex))
        ))
        #expect(enPinnedActions.contains { $0.title == "Stop Staying Always" })

        let zhPinnedSnap = makeSnapshot(language: .zh, harnesses: [pinnedHarness])
        let zhPinnedActions = flattenActions(in: UnifiedMenuModel.buildMenu(
            snapshot: zhPinnedSnap,
            presentation: .contextMenu(target: .harness(.codex))
        ))
        #expect(zhPinnedActions.contains { $0.title == "取消常驻桌面" })

        let enAnchoredSnap = makeSnapshot(language: .en, harnesses: [anchoredHarness])
        let enAnchoredActions = flattenActions(in: UnifiedMenuModel.buildMenu(
            snapshot: enAnchoredSnap,
            presentation: .contextMenu(target: .harness(.codex))
        ))
        #expect(enAnchoredActions.contains { $0.title == "Reset Position" })
        #expect(enAnchoredActions.contains { $0.title == "Always Stay on Desktop" })
    }
}
