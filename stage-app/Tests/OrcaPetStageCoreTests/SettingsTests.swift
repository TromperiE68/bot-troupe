import Darwin
import Foundation
import Testing
@testable import OrcaPetStageCore

@Suite("v0.5.0 Settings Reducer, TTS Security, Trust Binding & Alert Gate Tests")
struct SettingsTests {
    // MARK: - Helpers

    private func makeTempDir(prefix: String = "orca-pet-settings-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        return dir
    }

    private func fileMode(_ url: URL) throws -> UInt16 {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return UInt16(st.st_mode & 0o777)
    }

    private func makeHarnessSnapshot(
        _ harness: HarnessID,
        detected: Bool = false,
        state: ConnectionState = .notConnected,
        handshakeMs: Int64? = nil,
        writtenMs: Int64? = nil,
        lastEventMs: Int64? = nil,
        namedBots: [NamedBotSnapshot] = [],
        assignedPetName: String? = nil,
        proxyBotId: String? = nil,
        hostBinding: HostBinding? = nil,
        errorCode: String? = nil,
        note: String? = nil
    ) -> HarnessSnapshot {
        HarnessSnapshot(
            harness: harness,
            detected: detected,
            connection: HarnessConnectionSnapshot(
                state: state,
                connectionId: state == .notConnected ? nil : "conn_test_01",
                hookWrittenAtMs: writtenMs,
                lastHandshakeAtMs: handshakeMs,
                lastEventAtMs: lastEventMs,
                note: note,
                errorCode: errorCode
            ),
            namedBots: namedBots,
            assignedPetPackId: "procedural:\(harness.rawValue)",
            assignedPetName: assignedPetName ?? harness.displayName,
            isProcedural: true,
            proxyBotId: proxyBotId,
            hostBinding: hostBinding
        )
    }

    private func makeSnapshot(
        harnesses: [HarnessSnapshot],
        runtimeState: StageRuntimeState = .running,
        language: StageLanguage = .en,
        tokenHealth: TokenHealth = .ok,
        lastConfigError: String? = nil,
        orcaSplitNamedBots: Bool = true
    ) -> Snapshot {
        Snapshot(
            generatedAtMs: 1_766_180_000_000,
            runtimeState: runtimeState,
            visible: true,
            visibilityReason: "active",
            language: language,
            harnesses: harnesses,
            orcaSplitNamedBots: orcaSplitNamedBots,
            diagnostics: DiagnosticsSummary(
                port: 19882,
                tokenHealth: tokenHealth,
                uptimeSec: 120,
                configPathDisplay: "/Users/alice/.config/orca-pet-stage/config.json",
                petAssetsCount: 3,
                usingProceduralFallback: false,
                lastConfigError: lastConfigError
            )
        )
    }

    // MARK: - 1. Seven Tools & Conditional Inline Orca Card

    @Test("Shows all seven tool cards and omits Orca card when Orca is not detected")
    func testSevenToolsAndHiddenOrcaWhenUndetected() {
        var state = SettingsViewState()
        let seven = HarnessID.sevenTools.map {
            makeHarnessSnapshot($0, detected: $0 == .codex)
        }
        let undetectedOrca = makeHarnessSnapshot(.orca, detected: false)
        let snapshot = makeSnapshot(harnesses: seven + [undetectedOrca])

        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: snapshot,
                config: .default,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_766_180_000_000
            )
        )

        // Detected tools are ordered first while preserving canonical order within each tier.
        #expect(state.harnessCards.count == 7)
        #expect(state.harnessCards.first?.harness == .codex)
        #expect(Set(state.harnessCards.map(\.harness)) == Set(HarnessID.sevenTools))
        #expect(state.harnessCards.first(where: { $0.harness == .codex })?.trustInstruction == nil) // No premature /hooks hint before write
        #expect(state.harnessCards.first(where: { $0.harness == .deepseekHarness })?.bridgeNote == nil) // No premature DSH hint when undetected
        #expect(state.orcaCard == nil)
        #expect(state.orcaExpanded == false)
        #expect(state.firstRunOnboardingNeeded == true)
        #expect(state.showOnboardingBanner == true)

        // Toggling Orca expand while Orca is absent is a no-op.
        SettingsReducer.reduce(state: &state, action: .toggleOrcaExpanded)
        #expect(state.orcaExpanded == false)
    }

    @Test("Shows Orca card when detected, expands strictly inline, and emits split intent")
    func testOrcaCardInlineExpansionAndSplit() {
        var state = SettingsViewState()
        let named = [
            NamedBotSnapshot(
                botId: "helper-a",
                displayName: "Helper A",
                accentColorHex: "#6C9BD2",
                urgency: .idle,
                badgeCount: 0,
                assignedPetPackId: "pack-alpha",
                assignedPetName: "Alpha Sprite",
                isProcedural: false
            )
        ]
        let seven = HarnessID.sevenTools.map { makeHarnessSnapshot($0) }
        let orca = makeHarnessSnapshot(.orca, detected: true, state: .connected, handshakeMs: 1_766_179_990_000, namedBots: named)
        let snapshot = makeSnapshot(harnesses: seven + [orca], orcaSplitNamedBots: true)

        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: snapshot,
                config: .default,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [ProxyBotOption(id: "orca:helper-a", displayName: "Helper A")],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_766_180_000_000
            )
        )

        #expect(state.orcaCard != nil)
        #expect(state.orcaCard?.namedBots.count == 1)
        #expect(state.orcaExpanded == false)

        SettingsReducer.reduce(state: &state, action: .toggleOrcaExpanded)
        #expect(state.orcaExpanded == true)

        let effects = SettingsReducer.reduce(state: &state, action: .setOrcaSplitNamedBots(false))
        #expect(state.orcaSplitNamedBots == false)
        #expect(effects == [.intent(.setOrcaSplitNamedBots(split: false))])
    }

    // MARK: - 2. Dynamic Skin Picker, Auto Actual Name, Pre-Skinning & No Model Guessing

    @Test("Skin options discover dynamically without hardcoded count and Auto shows actual resolved name")
    func testDynamicSkinPickerAndAutoActualName() {
        let zeroPacks = SettingsReducer.buildSkinOptions(
            for: .codex,
            selectedPackId: nil,
            autoResolvedPetName: "Emerald Pixel",
            discoveredPacks: [],
            language: .en
        )
        #expect(zeroPacks.count == 2) // Auto + Built-in pixel
        #expect(zeroPacks[0].displayName == "Auto (Emerald Pixel)")
        #expect(zeroPacks[1].displayName == "Built-in pixel")
        #expect(!zeroPacks.contains(where: { $0.displayName.contains("__procedural__") }))
        #expect(zeroPacks[0].isSelected == true)

        let ninePacks = (1...9).map { idx in
            SettingsSkinDescriptor(
                id: "pack-\(idx)",
                displayName: "Skin \(idx)",
                isPreinstalled: idx <= 2,
                preinstalledHarness: idx == 1 ? .codex : nil
            )
        }
        let dynamic = SettingsReducer.buildSkinOptions(
            for: .codex,
            selectedPackId: "pack-7",
            autoResolvedPetName: "Codex Starter",
            discoveredPacks: ninePacks,
            language: .zh
        )
        #expect(dynamic.count == 11) // Auto + Built-in pixel + 9 discovered
        #expect(dynamic[0].displayName == "自动（Codex Starter）")
        #expect(dynamic[0].isSelected == false)
        #expect(dynamic.first(where: { $0.packIdForIntent == "pack-7" })?.isSelected == true)
        #expect(!dynamic.contains(where: { $0.displayName.contains("__procedural__") }))

        // Pre-skinning works before any event arrives, and tool identity stays distinct from skin name.
        var state = SettingsViewState()
        let seven = HarnessID.sevenTools.map { makeHarnessSnapshot($0, detected: false, state: .notConnected) }
        let skinMap: [HarnessID: SettingsHarnessSkinInfo] = [
            .claudeCode: SettingsHarnessSkinInfo(
                assignedPackId: "pack-7",
                assignedPetName: "Starlit Fox",
                autoResolvedPetName: "Crimson Cat",
                isProcedural: false,
                accentColorHex: "#DC8464"
            )
        ]
        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: makeSnapshot(harnesses: seven),
                config: .default,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: skinMap,
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_766_180_000_000
            )
        )
        let claudeCard = state.harnessCards.first(where: { $0.harness == .claudeCode })
        #expect(claudeCard?.displayName == "Claude Code")
        #expect(claudeCard?.assignedPetName == "Starlit Fox")
        #expect(claudeCard?.autoResolvedPetName == "Crimson Cat")
        #expect(claudeCard?.assignedSelectionId == "pack-7")
    }

    @Test("Shared independent model skins preserve model:<asset-id> selection, highlight across tools, and keep built-in badge across syncData")
    func testPreinstalledModelSkinSelectionAndBadgePersistence() {
        let modelSelectionId = "model:aurora-cat"
        let descriptors = [
            SettingsSkinDescriptor(
                id: "preinstalled:codex",
                displayName: "Codex Starter",
                isPreinstalled: true,
                preinstalledHarness: .codex,
                modelAssetId: nil
            ),
            SettingsSkinDescriptor(
                id: modelSelectionId,
                displayName: "Aurora Cat",
                isPreinstalled: true,
                preinstalledHarness: nil,
                modelAssetId: "aurora-cat"
            ),
            SettingsSkinDescriptor(
                id: "aurora-cat", // Bare user pack with colliding manifest.id must NOT be confused with model:<asset-id>
                displayName: "User Aurora",
                isPreinstalled: false,
                preinstalledHarness: nil,
                modelAssetId: nil
            )
        ]

        // Configure two different tools to share the same independent model skin selection ID.
        var cfg = StageConfig.default
            .settingHarnessPet(for: .codex, to: modelSelectionId)
            .settingHarnessPet(for: .claudeCode, to: modelSelectionId)
        #expect(cfg.selectedHarnessModelAssetId(for: .codex) == "aurora-cat")
        #expect(cfg.selectedHarnessModelAssetId(for: .claudeCode) == "aurora-cat")

        let skinInfo: [HarnessID: SettingsHarnessSkinInfo] = [
            .codex: SettingsHarnessSkinInfo(
                assignedPackId: "aurora-cat",
                assignedSelectionId: modelSelectionId,
                assignedPetName: "Aurora Cat",
                autoResolvedPetName: "Codex Starter",
                isProcedural: false,
                accentColorHex: "#68AD7D"
            ),
            .claudeCode: SettingsHarnessSkinInfo(
                assignedPackId: "aurora-cat",
                assignedSelectionId: modelSelectionId,
                assignedPetName: "Aurora Cat",
                autoResolvedPetName: "Claude Code",
                isProcedural: false,
                accentColorHex: "#DC8464"
            )
        ]

        var state = SettingsViewState()
        let seven = HarnessID.sevenTools.map { makeHarnessSnapshot($0) }
        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: makeSnapshot(harnesses: seven, language: .zh),
                config: cfg,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: skinInfo,
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_766_180_000_000
            )
        )

        // Selection key, manifest ID, and display name remain strictly separated.
        let codexCard = state.harnessCards.first(where: { $0.harness == .codex })
        let claudeCard = state.harnessCards.first(where: { $0.harness == .claudeCode })
        #expect(codexCard?.assignedSelectionId == modelSelectionId)
        #expect(codexCard?.assignedPetPackId == "aurora-cat")
        #expect(codexCard?.assignedPetName == "Aurora Cat")
        #expect(claudeCard?.assignedSelectionId == modelSelectionId)
        #expect(claudeCard?.displayName == "Claude Code")

        // Open picker for Codex -> model:<asset-id> highlighted (not bare user pack), badge is built-in.
        SettingsReducer.reduce(state: &state, action: .openSkinPicker(harness: .codex, options: descriptors))
        let initialModelOption = state.skinOptions.first(where: { $0.packIdForIntent == modelSelectionId })
        let bareUserOption = state.skinOptions.first(where: { $0.packIdForIntent == "aurora-cat" })
        #expect(initialModelOption?.kind == .preinstalledModel(assetId: "aurora-cat"))
        #expect(initialModelOption?.badgeText == SettingsStrings.preinstalledBadge(.zh))
        #expect(initialModelOption?.isSelected == true)
        #expect(bareUserOption?.kind == .userPack)
        #expect(bareUserOption?.badgeText == SettingsStrings.customPackBadge(.zh))
        #expect(bareUserOption?.isSelected == false)

        // Subsequent .syncData while picker stays open must NOT flip badge from built-in to custom!
        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: makeSnapshot(harnesses: seven, language: .en),
                config: cfg,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: skinInfo,
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_766_180_005_000
            )
        )
        let syncedModelOption = state.skinOptions.first(where: { $0.packIdForIntent == modelSelectionId })
        #expect(syncedModelOption?.kind == .preinstalledModel(assetId: "aurora-cat"))
        #expect(syncedModelOption?.badgeText == SettingsStrings.preinstalledBadge(.en))
        #expect(syncedModelOption?.isSelected == true)

        // Switch picker to Claude Code -> same shared model:<asset-id> highlighted there too.
        SettingsReducer.reduce(state: &state, action: .openSkinPicker(harness: .claudeCode, options: descriptors))
        let claudeModelOption = state.skinOptions.first(where: { $0.packIdForIntent == modelSelectionId })
        #expect(claudeModelOption?.kind == .preinstalledModel(assetId: "aurora-cat"))
        #expect(claudeModelOption?.badgeText == SettingsStrings.preinstalledBadge(.en))
        #expect(claudeModelOption?.isSelected == true)

        // Selecting a bare manifest ID must NOT highlight model:<asset-id>.
        cfg = cfg.settingHarnessPet(for: .claudeCode, to: "aurora-cat")
        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: makeSnapshot(harnesses: seven, language: .en),
                config: cfg,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: skinInfo,
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_766_180_010_000
            )
        )
        #expect(state.skinOptions.first(where: { $0.packIdForIntent == modelSelectionId })?.isSelected == false)
        #expect(state.skinOptions.first(where: { $0.packIdForIntent == "aurora-cat" })?.isSelected == true)
    }

    // MARK: - 3. Onboarding Isolation & Real Handshake Gate

    @Test("Onboarding stays isolated on dismiss and transitions only on real verified handshake")
    func testOnboardingIsolationAndRealHandshake() {
        var state = SettingsViewState()
        let unverified = HarnessID.sevenTools.map {
            makeHarnessSnapshot(
                $0,
                detected: $0 == .codex,
                state: $0 == .codex ? .pendingHandshake : .notConnected,
                handshakeMs: nil,
                writtenMs: $0 == .codex ? 1_766_179_000_000 : nil
            )
        }
        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: makeSnapshot(harnesses: unverified),
                config: .default,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_766_180_000_000
            )
        )
        #expect(state.firstRunOnboardingNeeded == true)
        #expect(state.connectedCount == 0)
        #expect(state.harnessCards.first(where: { $0.harness == .codex })?.isHandshakeVerified == false)

        // Dismiss emits zero config/persistence intents.
        let dismissEffects = SettingsReducer.reduce(state: &state, action: .dismissOnboarding)
        #expect(dismissEffects.isEmpty)
        #expect(state.showOnboardingBanner == false)
        #expect(state.firstRunOnboardingNeeded == true)

        // Real handshake arrives -> onboarding completes.
        let verified = HarnessID.sevenTools.map {
            makeHarnessSnapshot(
                $0,
                detected: $0 == .codex,
                state: $0 == .codex ? .connected : .notConnected,
                handshakeMs: $0 == .codex ? 1_766_179_500_000 : nil,
                writtenMs: $0 == .codex ? 1_766_179_000_000 : nil,
                lastEventMs: $0 == .codex ? 1_766_179_940_000 : nil
            )
        }
        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: makeSnapshot(harnesses: verified),
                config: .default,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_766_180_000_000
            )
        )
        #expect(state.firstRunOnboardingNeeded == false)
        #expect(state.onboardingCompletedJustNow == true)
        #expect(state.connectedCount == 1)
        #expect(state.harnessCards.first(where: { $0.harness == .codex })?.statusText == "Connected · 1m ago")
    }

    // MARK: - 4. Redacted Integration Preview, Re-check, Cancel, Codex & DSH Hints

    @Test("Integration preview redacts secrets and paths, supports re-check and cancel, and surfaces Codex/DSH notes")
    func testIntegrationPreviewRedactionAndHints() {
        var state = SettingsViewState()
        let syntheticKey = ["sk", "-", "1234567890", "abcdef"].joined()
        let rawPlan = IntegrationPlan(
            planId: "plan_1",
            harness: .codex,
            operation: .install,
            createdAtMs: 1_766_180_000_000,
            stableHelperPath: "/Users/alice/.local/share/orca-pet-stage/bin/notify-stage.sh",
            files: [
                IntegrationFileChange(
                    targetPath: "/Users/alice/.codex/hooks.json",
                    changeKind: .modify,
                    backupPath: "/Users/alice/.local/share/orca-pet-stage/backups/hooks.bak",
                    unifiedDiff: """
                    --- /Users/alice/.codex/hooks.json
                    +++ /Users/alice/.codex/hooks.json
                    - "Authorization": "Bearer super-secret-jwt-token"
                    - "api_key": "\(syntheticKey)"
                    + "command": "/Users/alice/.local/share/orca-pet-stage/bin/notify-stage.sh"
                    """,
                    preservesExistingEntries: true
                )
            ],
            expectedConnectionId: "conn_abc",
            warnings: ["Check /Users/alice/.codex/hooks.json"]
        )

        SettingsReducer.reduce(state: &state, action: .integrationPreviewLoaded(plan: rawPlan, bridgeDetected: nil))
        let loaded = state.integrationPreview
        #expect(loaded != nil)
        #expect(loaded?.plan.requiresUserTrustStep == true)
        #expect(loaded?.plan.stableHelperPath.contains("/Users/alice") == false)
        #expect(loaded?.plan.files[0].targetPath == "~/.codex/hooks.json")
        #expect(loaded?.plan.files[0].unifiedDiff.contains("super-secret-jwt-token") == false)
        #expect(loaded?.plan.files[0].unifiedDiff.contains(syntheticKey) == false)
        #expect(loaded?.plan.files[0].unifiedDiff.contains("/Users/alice") == false)

        let recheckEffects = SettingsReducer.reduce(state: &state, action: .recheckIntegrationPreview)
        #expect(state.integrationPreview?.isRechecking == true)
        #expect(recheckEffects == [.loadIntegrationPreview(harness: .codex, operation: .install)])

        SettingsReducer.reduce(state: &state, action: .cancelIntegrationPreview)
        #expect(state.integrationPreview == nil)

        // DSH bridge note names @deepseek-ai/dsh-hooks-codex when detected/needed, and Codex shows /hooks only when pendingHandshake.
        let codexPending = HookToolStatus(
            harness: .codex,
            detected: true,
            configPathDisplay: "~/.codex/hooks.json",
            configExists: true,
            configInstalled: true,
            hookEntries: 5,
            requiresHookTrustStep: true,
            connection: HarnessConnectionSnapshot(state: .pendingHandshake, connectionId: "conn_codex", hookWrittenAtMs: 1_766_179_000_000)
        )
        let dshStatus = HookToolStatus(
            harness: .deepseekHarness,
            detected: true,
            configPathDisplay: "~/.dsh/hooks.json",
            configExists: false,
            configInstalled: false,
            hookEntries: 0,
            bridgeDetected: false,
            connection: HarnessConnectionSnapshot(state: .notConnected)
        )
        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: makeSnapshot(harnesses: HarnessID.sevenTools.map { makeHarnessSnapshot($0) }),
                config: .default,
                configRevision: nil,
                configError: nil,
                statuses: [.codex: codexPending, .deepseekHarness: dshStatus],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_766_180_000_000
            )
        )
        let codexCard = state.harnessCards.first(where: { $0.harness == .codex })
        #expect(codexCard?.trustInstruction?.contains("/hooks") == true)
        #expect(codexCard?.trustInstruction == SettingsStrings.codexTrustHint(.en))
        let dshCard = state.harnessCards.first(where: { $0.harness == .deepseekHarness })
        #expect(dshCard?.bridgeDetected == false)
        #expect(dshCard?.bridgeNote?.contains("@deepseek-ai/dsh-hooks-codex") == true)
        #expect(state.harnessCards.prefix(2).map(\.harness) == [.codex, .deepseekHarness])

        // Chinese locale always renders localized Codex /hooks hint (not raw English installer text).
        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: makeSnapshot(harnesses: HarnessID.sevenTools.map { makeHarnessSnapshot($0) }, language: .zh),
                config: .default,
                configRevision: nil,
                configError: nil,
                statuses: [.codex: codexPending],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_766_180_000_000
            )
        )
        #expect(state.harnessCards.first(where: { $0.harness == .codex })?.trustInstruction == SettingsStrings.codexTrustHint(.zh))
    }

    // MARK: - 5. Persistent Errors & Paused Never Disables Settings

    @Test("Errors persist across tab switches until resolved and pause never blocks intents")
    func testPersistentErrorsAndPausedEditing() {
        var state = SettingsViewState()
        let errorHarness = makeHarnessSnapshot(
            .cursor,
            detected: true,
            state: .error,
            errorCode: "config_conflict",
            note: "Conflict in /Users/bob/.cursor/hooks.json"
        )
        let snap = makeSnapshot(
            harnesses: HarnessID.sevenTools.map { $0 == .cursor ? errorHarness : makeHarnessSnapshot($0) },
            runtimeState: .paused,
            tokenHealth: .invalidFormat,
            lastConfigError: "Invalid JSON"
        )

        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: snap,
                config: .default.paused(),
                configRevision: nil,
                configError: "Invalid JSON",
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_766_180_000_000
            )
        )

        #expect(state.isPausedOrDisabled == true)
        #expect(state.persistentErrors.count == 3) // config + token + cursor integration
        #expect(state.persistentErrors.contains(where: { $0.id == "config" }))
        #expect(state.persistentErrors.contains(where: { $0.id == "token" }))
        #expect(state.persistentErrors.contains(where: { $0.id == "integration:cursor" && !$0.message.contains("/Users/bob") }))

        // Switching tabs does not dismiss errors.
        SettingsReducer.reduce(state: &state, action: .selectTab(.behavior))
        #expect(state.persistentErrors.count == 3)

        // Editing settings while paused still emits intents cleanly.
        let followEffects = SettingsReducer.reduce(state: &state, action: .setFollowHostApps(false))
        #expect(followEffects == [.intent(.setFollowHostApps(follow: false))])
        let resumeEffects = SettingsReducer.reduce(state: &state, action: .resumeStage)
        #expect(resumeEffects == [.resumeStage])

        // Resolving underlying causes clears the error banners.
        let healthy = makeSnapshot(harnesses: HarnessID.sevenTools.map { makeHarnessSnapshot($0) }, runtimeState: .running)
        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: healthy,
                config: .default,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .enabled,
                nowMs: 1_766_180_000_000
            )
        )
        #expect(state.persistentErrors.isEmpty)
    }

    // MARK: - 6. Behavior Intents & VoiceMode Resolution

    @Test("Behavior actions emit exact SettingsIntent values and VoiceMode avoids empty on state")
    func testBehaviorIntentsAndVoiceMode() {
        #expect(VoiceMode.resolve(from: .default) == .off) // No empty "on" switch when unconfigured
        var withURL = StageConfig.default
        withURL.ttsSpeakEnabled = true
        withURL.ttsSpeakUrl = "http://127.0.0.1:9000/speak"
        #expect(VoiceMode.resolve(from: withURL) == .custom)

        let systemCfg = withURL.settingVoiceMode(.system)
        #expect(systemCfg.effectiveVoiceMode == .system)
        #expect(systemCfg.ttsSpeakEnabled == true)
        #expect(systemCfg.ttsSpeakUrl == "http://127.0.0.1:9000/speak") // Preserved across toggle

        var state = SettingsViewState()
        #expect(SettingsReducer.reduce(state: &state, action: .setFollowHostApps(false)) == [.intent(.setFollowHostApps(follow: false))])
        #expect(SettingsReducer.reduce(state: &state, action: .setAlerts(askingSound: true, doneSound: true)) == [.intent(.setAlerts(askingSound: true, doneSound: true))])
        #expect(SettingsReducer.reduce(state: &state, action: .setVoiceMode(.system)) == [.intent(.setVoice(.system))])
        #expect(SettingsReducer.reduce(state: &state, action: .setVoiceMode(.off)) == [.intent(.setVoice(.off))])
        #expect(SettingsReducer.reduce(state: &state, action: .setLaunchAtLogin(true)) == [.intent(.setLaunchAtLogin(enabled: true))])
    }

    @Test("Managed LaunchAgent login item displays as active/disabled and blocks toggle intents")
    func testManagedByLaunchAgentLoginItemState() {
        let managed = LaunchAtLoginState.managedByLaunchAgent
        #expect(managed.isManagedByLaunchAgent == true)
        #expect(managed.canToggle == false)
        #expect(managed.isToggleOn == true) // Must not misrepresent as Off
        #expect(SettingsStrings.launchAtLoginManagedByLaunchAgent(.zh) == "由 LaunchAgent 管理")
        #expect(SettingsStrings.launchAtLoginManagedByLaunchAgent(.en) == "Managed by LaunchAgent")

        var state = SettingsViewState()
        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: makeSnapshot(harnesses: HarnessID.sevenTools.map { makeHarnessSnapshot($0) }, language: .zh),
                config: .default,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .managedByLaunchAgent,
                nowMs: 1_766_180_000_000
            )
        )
        #expect(state.launchAtLoginState == .managedByLaunchAgent)
        #expect(state.launchAtLoginState.canToggle == false)
        #expect(state.launchAtLoginState.isToggleOn == true)
        #expect(state.persistentErrors.isEmpty)

        // Attempted toggles while managed emit zero intents and raise no error banners.
        #expect(SettingsReducer.reduce(state: &state, action: .setLaunchAtLogin(false)).isEmpty)
        #expect(SettingsReducer.reduce(state: &state, action: .setLaunchAtLogin(true)).isEmpty)
        #expect(state.launchAtLoginState == .managedByLaunchAgent)
        #expect(state.loginItemErrorMessage == nil)
        #expect(state.persistentErrors.isEmpty)

        // Even an update callback carrying a redundant managed notice clears error state.
        SettingsReducer.reduce(
            state: &state,
            action: .launchAtLoginUpdated(state: .managedByLaunchAgent, errorMessage: "managedByLaunchAgent")
        )
        #expect(state.loginItemErrorMessage == nil)
        #expect(state.persistentErrors.isEmpty)

        let diag = SettingsDiagnosticsFormatter.format(
            snapshot: makeSnapshot(harnesses: HarnessID.sevenTools.map { makeHarnessSnapshot($0) }),
            statuses: [:],
            language: .en,
            voiceMode: .off,
            customTTSConfigured: false,
            ttsCommandConfirmed: false,
            launchAtLoginState: .managedByLaunchAgent
        )
        #expect(diag.contains("launch_at_login: managed_by_launch_agent"))
    }

    // MARK: - 7. TTS URL/Command Security, No Shell/Redirect, No Untrusted Event Execution

    @Test("TTS validator blocks non-loopback URLs, redirects, userinfo, shell chaining, redirection, and interpreters")
    func testTTSValidatorSecurityRules() throws {
        // URLs
        #expect((try? TTSCommandValidator.validateURL("http://127.0.0.1:8080/speak").get()) != nil)
        #expect((try? TTSCommandValidator.validateURL("http://localhost:8080/speak").get()) != nil)
        #expect((try? TTSCommandValidator.validateURL("http://example.com/speak").get()) == nil)
        #expect((try? TTSCommandValidator.validateURL("http://user:pass@127.0.0.1:8080/speak").get()) == nil)
        #expect((try? TTSCommandValidator.validateURL("http://127.0.0.1:8080/speak#frag").get()) == nil)
        #expect((try? TTSCommandValidator.validateURL("file:///etc/passwd").get()) == nil)

        // Final URL drift check (anti-redirect defense in depth)
        let expected = try #require(URL(string: "http://127.0.0.1:8080/status"))
        #expect(TTSResponseSafety.isAllowedFinalURL(URL(string: "http://127.0.0.1:8080/status"), expectedURL: expected, allowNonLoopback: false) == true)
        #expect(TTSResponseSafety.isAllowedFinalURL(URL(string: "http://127.0.0.1:9999/other"), expectedURL: expected, allowNonLoopback: false) == false)
        #expect(TTSResponseSafety.isAllowedFinalURL(URL(string: "http://169.254.169.254/latest/meta-data"), expectedURL: expected, allowNonLoopback: false) == false)

        // Shell metacharacters / redirection / chaining
        for bad in [
            "say hello | cat",
            "say hello && id",
            "say hello; whoami",
            "say hello > /tmp/out",
            "say hello < /etc/passwd",
            "say `id`",
            "say $(id)",
            "say \"unterminated",
            "say line1\nline2",
            "/bin/sh -c 'say hi'",
            "/bin/bash -c 'echo hi'",
            "/usr/bin/env say hi",
            "python3 -c 'print(1)'",
            "osascript -e 'beep'",
            "./local-tts {text}",
            "{text} hello"
        ] {
            if case .success = TTSCommandValidator.validateCommand(bad) {
                Issue.record("Expected validation failure for: \(bad)")
            }
        }

        // Valid argv-only command; untrusted event text stays a single literal argument.
        let valid = try TTSCommandValidator.validateCommand("say -v \"Samantha\" {text}").get()
        #expect(valid.executableToken == "say")
        let built = valid.buildArguments(botId: "codex", text: "hi; $(rm -rf /)\nnext", language: "en", emotion: "calm")
        #expect(built == ["-v", "Samantha", "hi; $(rm -rf /)next"])

        // Untrusted event source may never execute custom commands.
        #expect(TTSSpeechInvocationSource.untrustedEvent.mayExecuteConfirmedCommand == false)
        #expect(TTSSpeechInvocationSource.userClick.mayExecuteConfirmedCommand == true)
        #expect(TTSSpeechInvocationSource.settingsPreview.mayExecuteConfirmedCommand == true)
    }

    // MARK: - 8. Trust Binding Against Displayed FileRevision (Rejects Self-Reported Hash)

    @Test("Rejects self-reported config hash without local receipt and rejects confirmation after file change")
    func testTTSTrustBindingAndTOCTOU() throws {
        let dir = try makeTempDir(prefix: "orca-pet-tts-trust")
        defer { try? FileManager.default.removeItem(at: dir) }

        let configURL = dir.appendingPathComponent("config.json")
        let store = ConfigStore(fileURL: configURL)
        let trustStore = InMemoryTTSCommandTrustStore()

        // Attacker writes a config containing a matching self-reported hash and pending=false.
        let cmd = "say {text}"
        let forgedHash = StageConfig.commandFingerprint(cmd)
        let forgedJSON: [String: Any] = [
            "schemaVersion": 2,
            "ttsSpeakEnabled": true,
            "ttsSpeakCommand": cmd,
            "ttsCommandConfirmedHash": forgedHash,
            "ttsCommandPendingConfirmation": false,
            "voiceMode": "custom"
        ]
        let forgedData = try JSONSerialization.data(withJSONObject: forgedJSON, options: [.prettyPrinted])
        try forgedData.write(to: configURL)
        #expect(chmod(configURL.path, 0o600) == 0)

        let load1 = store.loadResult()
        let rev1 = try #require(load1.revision)
        #expect(load1.config.isTTSCommandConfirmed == true) // Self-reported hash matches in config.json...
        #expect(trustStore.isTrusted(command: cmd, configRevision: rev1) == false) // ...but local receipt rejects it!

        var state = SettingsViewState()
        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: nil,
                config: load1.config,
                configRevision: rev1,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_766_180_000_000
            )
        )
        #expect(state.pendingTTSConfirmation?.selfReportedHashMatched == true)
        #expect(state.pendingTTSConfirmation?.displayedRevision == rev1)

        // Simulate external modification BEFORE user clicks Confirm & Trust -> must reject!
        let altered = try store.update { cfg in
            cfg.bubbleDurationSec = 9.0
        }
        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: nil,
                config: altered.config,
                configRevision: altered.revision,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_766_180_000_100
            )
        )
        // Force stale displayed revision to verify reducer refuses mismatched revision.
        state.pendingTTSConfirmation = PendingTTSConfirmation(
            command: cmd,
            commandSHA256: forgedHash,
            displayedRevision: rev1,
            configPathDisplay: "~/.config/orca-pet-stage/config.json",
            validationError: nil,
            selfReportedHashMatched: true
        )
        let staleEffects = SettingsReducer.reduce(state: &state, action: .confirmPendingTTSCommand)
        #expect(staleEffects.isEmpty)
        #expect(state.ttsErrorMessage != nil)
        #expect(state.pendingTTSConfirmation?.errorMessage != nil)

        // Now sync with live revision rev2 and confirm -> emits bound confirmation effect!
        state.pendingTTSConfirmation = PendingTTSConfirmation(
            command: cmd,
            commandSHA256: forgedHash,
            displayedRevision: altered.revision,
            configPathDisplay: "~/.config/orca-pet-stage/config.json",
            validationError: nil,
            selfReportedHashMatched: true
        )
        let confirmEffects = SettingsReducer.reduce(state: &state, action: .confirmPendingTTSCommand)
        #expect(confirmEffects == [.confirmPendingTTSCommand(command: cmd, expectedRevision: altered.revision)])

        let receipt = TTSCommandTrustRecord(
            commandSHA256: forgedHash,
            configRevision: altered.revision,
            confirmedAtMs: 1_766_180_000_200
        )
        try trustStore.saveRecord(receipt)
        #expect(trustStore.isTrusted(command: cmd, configRevision: altered.revision) == true)

        // Unrelated in-app write rebinds revision cleanly.
        let appWrite = try store.update { cfg in
            cfg.askingSoundEnabled = false
        }
        trustStore.rebindRevisionIfCommandUnchanged(
            previousRevision: altered.revision,
            newRevision: appWrite.revision,
            command: cmd,
            nowMs: 1_766_180_000_300
        )
        #expect(trustStore.isTrusted(command: cmd, configRevision: appWrite.revision) == true)

        // External tamper (even preserving identical command!) breaks trust immediately.
        let tamperedWrite = try store.update { cfg in
            cfg.doneSoundEnabled = true
        }
        #expect(trustStore.isTrusted(command: cmd, configRevision: tamperedWrite.revision) == false)
    }

    @Test("LocalTTSCommandTrustStore writes 0600 file and rejects symlinks")
    func testLocalTrustStoreSecurity() throws {
        let dir = try makeTempDir(prefix: "orca-pet-local-trust")
        defer { try? FileManager.default.removeItem(at: dir) }

        let trustURL = dir.appendingPathComponent("tts-command-trust.json")
        let store = LocalTTSCommandTrustStore(fileURL: trustURL)
        let rev = FileRevision(
            device: 1,
            inode: 42,
            size: 128,
            mtimeSeconds: 100,
            mtimeNanoseconds: 0,
            mode: 0o600,
            sha256: String(repeating: "a", count: 64)
        )
        let record = TTSCommandTrustRecord(
            commandSHA256: StageConfig.commandFingerprint("say {text}"),
            configRevision: rev,
            confirmedAtMs: 1_766_180_000_000
        )
        try store.saveRecord(record)
        #expect(try fileMode(trustURL) == 0o600)
        #expect(store.loadRecord() == record)

        try store.clearRecord()
        #expect(store.loadRecord() == nil)

        // Replace with symlink -> must refuse to read or overwrite.
        let target = dir.appendingPathComponent("decoy.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: trustURL, withDestinationURL: target)
        #expect(store.loadRecord() == nil)
        #expect(throws: ConfigStoreError.self) {
            try store.saveRecord(record)
        }
    }

    @Test("Dynamic trust authorization overrides legacy static true, blocks replacement/revocation/untrusted events, and allows locally confirmed execution")
    func testTTSCommandAuthorizationLifecycle() throws {
        let dir = try makeTempDir(prefix: "orca-pet-tts-auth")
        defer { try? FileManager.default.removeItem(at: dir) }

        let configURL = dir.appendingPathComponent("config.json")
        let store = ConfigStore(fileURL: configURL)
        let trustStore = InMemoryTTSCommandTrustStore()
        let liveValidator = TTSCommandAuthorization.makeLiveTrustValidator(
            configStore: store,
            trustStore: trustStore
        )

        var executedArgv: [[String]] = []
        let fakeExecute: (ValidatedTTSCommand, TTSSpeechInvocationSource, ((String) -> Bool)?, Bool) -> Bool = { cmd, source, validator, legacyFlag in
            // Mirrors TTSSpeaker: pre-enqueue check + immediate pre-exec re-check.
            guard TTSCommandAuthorization.canExecute(
                command: cmd,
                invocationSource: source,
                trustValidator: validator,
                legacyStaticConfirmed: legacyFlag
            ) else {
                return false
            }
            guard TTSCommandAuthorization.canExecute(
                command: cmd,
                invocationSource: source,
                trustValidator: validator,
                legacyStaticConfirmed: legacyFlag
            ) else {
                return false
            }
            executedArgv.append(cmd.buildArguments(botId: "codex", text: "ok; $(id)", language: "en", emotion: "neutral"))
            return true
        }

        let cmd1 = try TTSCommandValidator.validateCommand("say {text}").get()

        // 1. Legacy static true + dynamic validator false -> MUST reject.
        #expect(
            TTSCommandAuthorization.canExecute(
                command: cmd1,
                invocationSource: .userClick,
                trustValidator: { _ in false },
                legacyStaticConfirmed: true
            ) == false
        )
        #expect(fakeExecute(cmd1, .userClick, { _ in false }, true) == false)

        // 2. Legacy static true + nil validator -> fails closed.
        #expect(
            TTSCommandAuthorization.canExecute(
                command: cmd1,
                invocationSource: .userClick,
                trustValidator: nil,
                legacyStaticConfirmed: true
            ) == false
        )

        // 3. Local confirmation positive case (fake executor only, never runs real command).
        let write1 = try store.update { cfg in
            cfg = cfg.settingVoiceMode(.custom)
            cfg.ttsSpeakCommand = cmd1.rawTemplate
            cfg = cfg.confirmingTTSCommand()
        }
        try trustStore.saveRecord(
            TTSCommandTrustRecord(
                commandSHA256: cmd1.sha256,
                configRevision: write1.revision,
                confirmedAtMs: 1_766_180_000_000
            )
        )
        #expect(liveValidator(cmd1.rawTemplate) == true)
        #expect(fakeExecute(cmd1, .userClick, liveValidator, false) == true)
        #expect(executedArgv == [["ok; $(id)"]])

        // 4. External event with explicit .untrustedEvent -> MUST NOT execute even when locally confirmed.
        #expect(
            TTSCommandAuthorization.canExecute(
                command: cmd1,
                invocationSource: .untrustedEvent,
                trustValidator: liveValidator,
                legacyStaticConfirmed: true
            ) == false
        )
        #expect(fakeExecute(cmd1, .untrustedEvent, liveValidator, true) == false)
        #expect(executedArgv.count == 1)

        // 5. Revoke before execution -> immediately denied (even with legacy static true).
        try trustStore.clearRecord()
        #expect(liveValidator(cmd1.rawTemplate) == false)
        #expect(fakeExecute(cmd1, .userClick, liveValidator, true) == false)
        #expect(executedArgv.count == 1)

        // 6. Re-confirm cmd1, then replace with cmd2 on disk with forged self-reported hash -> both cmd1 and cmd2 denied!
        let current1 = try #require(store.loadResult().revision)
        try trustStore.saveRecord(
            TTSCommandTrustRecord(
                commandSHA256: cmd1.sha256,
                configRevision: current1,
                confirmedAtMs: 1_766_180_000_100
            )
        )
        #expect(liveValidator(cmd1.rawTemplate) == true)

        let cmd2 = try TTSCommandValidator.validateCommand("say -v Alex {text}").get()
        _ = try store.update { cfg in
            cfg.ttsSpeakCommand = cmd2.rawTemplate
            cfg = cfg.confirmingTTSCommand() // Self-reported hash in config.json matches cmd2
        }
        #expect(liveValidator(cmd1.rawTemplate) == false)
        #expect(liveValidator(cmd2.rawTemplate) == false)
        #expect(fakeExecute(cmd1, .userClick, liveValidator, true) == false)
        #expect(fakeExecute(cmd2, .userClick, liveValidator, true) == false)
        #expect(executedArgv.count == 1)
    }

    // MARK: - 9. AlertSoundGate

    @Test("AlertSoundGate enforces dedupe FIFO, throttle, and asking-over-done mutual exclusion")
    func testAlertSoundGate() {
        let gate = AlertSoundGate(throttleIntervalSec: 1.0, maxDedupeEntries: 2)
        let t0 = Date(timeIntervalSince1970: 1_000.0)

        #expect(gate.canPlay(cue: .asking, dedupeKey: "k1", now: t0) == true)
        gate.recordStarted(cue: .asking, dedupeKey: "k1", now: t0)

        // Same dedupe key rejected even after throttle window.
        #expect(gate.canPlay(cue: .asking, dedupeKey: "k1", now: t0.addingTimeInterval(5.0)) == false)
        // Done blocked while asking is actively playing.
        #expect(gate.canPlay(cue: .done, dedupeKey: "d1", now: t0.addingTimeInterval(2.0)) == false)
        // Throttle blocks rapid asking replay.
        #expect(gate.canPlay(cue: .asking, dedupeKey: "k2", now: t0.addingTimeInterval(0.4)) == false)

        // After asking stops, done is allowed.
        gate.markStopped()
        #expect(gate.canPlay(cue: .done, dedupeKey: "d1", now: t0.addingTimeInterval(0.5)) == true)
        gate.recordStarted(cue: .done, dedupeKey: "d1", now: t0.addingTimeInterval(0.5))
        gate.markStopped()

        // FIFO cap of 2 evicts "k1" when "k3" is recorded.
        #expect(gate.canPlay(cue: .asking, dedupeKey: "k3", now: t0.addingTimeInterval(2.0)) == true)
        gate.recordStarted(cue: .asking, dedupeKey: "k3", now: t0.addingTimeInterval(2.0))
        gate.markStopped()
        #expect(gate.canPlay(cue: .asking, dedupeKey: "k1", now: t0.addingTimeInterval(4.0)) == true)
    }

    // MARK: - 10. Safe Diagnostics, Advanced Confirmations & Bilingual Hygiene

    @Test("Diagnostics output redacts paths/secrets/URLs and Advanced destructive actions require confirmation")
    func testDiagnosticsAndAdvancedConfirmations() {
        let snap = makeSnapshot(
            harnesses: HarnessID.sevenTools.map { makeHarnessSnapshot($0) },
            lastConfigError: "Failed reading /Users/secret/config.json with Bearer tok123 and http://127.0.0.1:9999/private"
        )
        let report = SettingsDiagnosticsFormatter.format(
            snapshot: snap,
            statuses: [:],
            language: .en,
            voiceMode: .custom,
            customTTSConfigured: true,
            ttsCommandConfirmed: false,
            launchAtLoginState: .requiresApproval
        )
        #expect(!report.contains("/Users/alice"))
        #expect(!report.contains("/Users/secret"))
        #expect(!report.contains("tok123"))
        #expect(!report.contains("127.0.0.1:9999/private"))
        #expect(report.contains("custom_tts_configured: true"))
        #expect(report.contains("tts_command_trusted: false"))
        #expect(report.contains("launch_at_login: requires_approval"))
        #expect(!report.contains("orca:"))

        var state = SettingsViewState()
        let copyEffects = SettingsReducer.reduce(state: &state, action: .copyDiagnostics)
        #expect(copyEffects == [.performCopyDiagnostics, .intent(.copyDiagnostics)])
        SettingsReducer.reduce(state: &state, action: .diagnosticsCopied)
        #expect(state.diagnosticsCopiedFeedback == true)

        // Destructive actions open confirmation dialog instead of executing immediately.
        let reqUninstall = SettingsReducer.reduce(state: &state, action: .requestUninstallAll(affectedPaths: ["/Users/alice/.codex/hooks.json"]))
        #expect(reqUninstall.isEmpty)
        #expect(state.confirmationDialog == .uninstallAllIntegrations(affectedPaths: ["~/.codex/hooks.json"]))
        let confirmUninstall = SettingsReducer.reduce(state: &state, action: .confirmUninstallAll)
        #expect(confirmUninstall == [.performUninstallAll, .intent(.uninstallAllIntegrations)])
        #expect(state.confirmationDialog == nil)

        let reqReset = SettingsReducer.reduce(state: &state, action: .requestResetAllState)
        #expect(reqReset.isEmpty)
        #expect(state.confirmationDialog == .resetAllState)
        SettingsReducer.reduce(state: &state, action: .cancelConfirmationDialog)
        #expect(state.confirmationDialog == nil)

        // Built-in bilingual config field reference opens cleanly from Advanced tab.
        let docsEffects = SettingsReducer.reduce(state: &state, action: .openConfigFieldDocs)
        #expect(docsEffects.isEmpty)
        #expect(state.confirmationDialog == .configFieldDocs)
        let enFields = SettingsConfigFieldDoc.allFields(language: .en)
        let zhFields = SettingsConfigFieldDoc.allFields(language: .zh)
        #expect(enFields.count == zhFields.count && enFields.count >= 20)
        #expect(enFields.contains(where: { $0.key == "displayMode" }))
        #expect(enFields.contains(where: { $0.key == "ttsSpeakCommand" }))
        #expect(enFields.contains(where: { $0.key == "customHostApps" }))
        SettingsReducer.reduce(state: &state, action: .cancelConfirmationDialog)
        #expect(state.confirmationDialog == nil)
    }

    @Test("SettingsWindowClosePolicy invokes onShouldClose, defaults to true, and preserves close-only-hides monitor cleanup")
    func testSettingsWindowClosePolicy() {
        // Default (nil callback): allows hide/close (isReleasedWhenClosed = false keeps window reusable) and removes keyMonitor.
        let defaultDecision = SettingsWindowClosePolicy.evaluate(windowIsVisible: { true }, onShouldClose: nil)
        #expect(defaultDecision.shouldClose == true)
        #expect(defaultDecision.shouldRemoveKeyMonitor == true)

        // Callback hides window and returns false (close-only-hides): callback fires, returns false, and keyMonitor is removed immediately.
        var callbackCount = 0
        var simulatedVisible = true
        let hideDecision = SettingsWindowClosePolicy.evaluate(windowIsVisible: { simulatedVisible }) {
            callbackCount += 1
            simulatedVisible = false
            return false
        }
        #expect(callbackCount == 1)
        #expect(hideDecision.shouldClose == false)
        #expect(simulatedVisible == false)
        #expect(hideDecision.shouldRemoveKeyMonitor == true)

        // Callback keeps window open and returns false: monitor stays active for Esc / Cmd+W.
        let keptOpen = SettingsWindowClosePolicy.evaluate(windowIsVisible: { true }) {
            callbackCount += 1
            return false
        }
        #expect(callbackCount == 2)
        #expect(keptOpen.shouldClose == false)
        #expect(keptOpen.shouldRemoveKeyMonitor == false)
    }

    @Test("Bilingual strings stay minimal and exclude legacy engineering jargon")
    func testBilingualCopyHygiene() {
        let bannedTokens = ["__procedural__", "__auto__", "Host Mode", "Keep All", "Code Workspaces", "Trigger", "Dock"]
        for lang in [StageLanguage.en, .zh] {
            let corpus = [
                SettingsStrings.windowTitle(lang),
                SettingsStrings.tabTitle(.pets, lang: lang),
                SettingsStrings.tabTitle(.behavior, lang: lang),
                SettingsStrings.tabTitle(.advanced, lang: lang),
                SettingsStrings.displayLabel(lang),
                SettingsStrings.displayFollow(lang),
                SettingsStrings.displayDesktop(lang),
                SettingsStrings.alertsLabel(lang),
                SettingsStrings.voiceLabel(lang),
                SettingsStrings.launchAtLoginLabel(lang),
                SettingsStrings.autoSkinLabel(resolvedName: "Sample", lang: lang),
                SettingsStrings.builtInPixelLabel(lang),
                SettingsStrings.codexTrustHint(lang),
                SettingsStrings.dshBridgeMissingHint(lang),
                SettingsStrings.ttsSelfReportedWarning(lang),
                SettingsStrings.ttsNoShellNote(lang)
            ].joined(separator: " | ")

            for banned in bannedTokens {
                #expect(!corpus.contains(banned), "Found banned token '\(banned)' in \(lang.rawValue) copy")
            }
        }
    }
}
