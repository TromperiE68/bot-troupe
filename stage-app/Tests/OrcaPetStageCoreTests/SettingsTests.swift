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

    @Test("Only unconfigured tools need onboarding before the first activity")
    func onboardingBeforeActivity() {
        for lang in [StageLanguage.zh, .en] {
            for tool in [HarnessID.orca, .claudeCode] {
                var state = SettingsViewState()
                func sync(_ status: ConnectionState) {
                    let harness = makeHarnessSnapshot(tool, detected: true, state: status)
                    _ = SettingsReducer.reduce(state: &state, action: .syncData(
                        snapshot: makeSnapshot(harnesses: [harness], language: lang),
                        config: StageConfig(languageOverride: lang), configRevision: nil, configError: nil,
                        statuses: [:], skinInfoByHarness: [:], proxyBots: [], ttsCommandTrusted: false,
                        launchAtLoginState: .disabled, nowMs: 1_766_180_000_000))
                }
                sync(.notConnected)
                #expect(state.showOnboardingBanner)
                #expect(SettingsStrings.onboardingSubtitle(lang).contains(lang == .zh ? "接入" : "Connect"))
                sync(.pendingHandshake)
                #expect(!state.showOnboardingBanner)
                #expect(state.connectedCount == 0)
                let status = tool == .orca ? state.orcaCard?.statusText
                    : state.harnessCards.first(where: { $0.harness == tool })?.statusText
                #expect(status == (lang == .zh ? "等待首次活动" : "Waiting for first activity"))
                sync(.notConnected)
                #expect(state.showOnboardingBanner)
                _ = SettingsReducer.reduce(state: &state, action: .dismissOnboarding)
                sync(.notConnected)
                #expect(!state.showOnboardingBanner)
            }
        }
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
        state.orcaExpanded = false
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
        #expect(state.orcaExpanded == true)

        SettingsReducer.reduce(state: &state, action: .toggleOrcaExpanded)
        #expect(state.orcaExpanded == false)

        // Refreshing data keeps the user's collapsed state.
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
        #expect(enFields.contains(where: { $0.key == "pixelParticlesEnabled" && $0.defaultText == "true" }))
        #expect(zhFields.contains(where: { $0.key == "pixelParticlesEnabled" && $0.defaultText == "true" }))
        #expect(enFields.contains(where: { $0.key == "animationActivity" && $0.defaultText == "medium" }))
        #expect(zhFields.contains(where: { $0.key == "animationActivity" && $0.defaultText == "medium" }))
        SettingsReducer.reduce(state: &state, action: .cancelConfirmationDialog)
        #expect(state.confirmationDialog == nil)

        // Stage Effects toggle (pixelParticlesEnabled) defaults true, syncs from config, and emits side effect.
        #expect(state.pixelParticlesEnabled == true)
        #expect(SettingsStrings.stageEffectsLabel(.zh) == "舞台特效")
        #expect(SettingsStrings.stageEffectsLabel(.en) == "Stage Effects")
        let disableVFXEffects = SettingsReducer.reduce(state: &state, action: .setPixelParticlesEnabled(false))
        #expect(state.pixelParticlesEnabled == false)
        #expect(disableVFXEffects == [.setPixelParticlesEnabled(false)])
        let enableVFXEffects = SettingsReducer.reduce(state: &state, action: .setPixelParticlesEnabled(true))
        #expect(state.pixelParticlesEnabled == true)
        #expect(enableVFXEffects == [.setPixelParticlesEnabled(true)])

        // Animation Activity defaults to `.medium`, syncs Off/Low/Medium/High, and preserves pixelParticlesEnabled preference.
        #expect(state.animationActivity == .medium)
        #expect(SettingsStrings.animationActivityLabel(.zh) == "动画活跃度")
        #expect(SettingsStrings.animationActivityLabel(.en) == "Animation Activity")
        #expect(SettingsStrings.animationActivityOption(.off, lang: .zh) == "关闭静止")
        #expect(SettingsStrings.animationActivityOption(.off, lang: .en) == "Off (Static)")
        let setOffEffects = SettingsReducer.reduce(state: &state, action: .setAnimationActivity(.off))
        #expect(state.animationActivity == .off)
        #expect(state.pixelParticlesEnabled == true)
        #expect(setOffEffects == [.setAnimationActivity(.off)])
        let setLowEffects = SettingsReducer.reduce(state: &state, action: .setAnimationActivity(.low))
        #expect(state.animationActivity == .low)
        #expect(setLowEffects == [.setAnimationActivity(.low)])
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
                SettingsStrings.ttsNoShellNote(lang),
                SettingsStrings.orcaDetectedNotConnected(lang),
                SettingsStrings.orcaReceivingEvents(activeCount: 2, lang: lang)
            ].joined(separator: " | ")

            for banned in bannedTokens {
                #expect(!corpus.contains(banned), "Found banned token '\(banned)' in \(lang.rawValue) copy")
            }
        }
    }

    // MARK: - 10. Orca Presence States & Runtime App Icon Catalog

    private struct StubAppLocator: HarnessAppLocating {
        let bundleURLs: [String: URL]
        let existingPaths: Set<String>

        func applicationURL(forBundleIdentifier bundleId: String) -> URL? {
            bundleURLs[bundleId]
        }

        func fileExists(atPath path: String) -> Bool {
            existingPaths.contains(path)
        }
    }

    @Test("Orca card honestly reflects uninstalled, installed-waiting-plugin, and connected/active states without polluting sevenTools")
    func testOrcaThreePresenceStates() {
        #expect(!HarnessID.sevenTools.contains(.orca))
        let nowMs: Int64 = 1_766_180_000_000

        // 1. Not installed and no proxy bots -> card hidden
        var uninstalledState = SettingsViewState()
        let seven = HarnessID.sevenTools.map { makeHarnessSnapshot($0) }
        let uninstalledSnap = makeSnapshot(harnesses: seven + [makeHarnessSnapshot(.orca, detected: false)])
        SettingsReducer.reduce(
            state: &uninstalledState,
            action: .syncData(
                snapshot: uninstalledSnap,
                config: .default,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: nowMs,
                orcaAppInstalled: false
            )
        )
        #expect(uninstalledState.orcaCard == nil)

        // 1b. Not installed, but proxy bots exist -> card shows Not found / 未检测到
        var proxyOnlyState = SettingsViewState()
        let zhConfig = StageConfig(languageOverride: .zh)
        let uninstalledZhSnap = makeSnapshot(harnesses: seven + [makeHarnessSnapshot(.orca, detected: false)], language: .zh)
        SettingsReducer.reduce(
            state: &proxyOnlyState,
            action: .syncData(
                snapshot: uninstalledZhSnap,
                config: zhConfig,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [ProxyBotOption(id: "orca:helper", displayName: "Helper")],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: nowMs,
                orcaAppInstalled: false
            )
        )
        #expect(proxyOnlyState.orcaCard?.detected == false)
        #expect(proxyOnlyState.orcaCard?.statusText == SettingsStrings.notDetected(.zh))

        // 2. Installed locally without registration is distinct from pending activity.
        var installedWaitingZh = SettingsViewState()
        SettingsReducer.reduce(
            state: &installedWaitingZh,
            action: .syncData(
                snapshot: uninstalledZhSnap,
                config: zhConfig,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [ProxyBotOption(id: "orca:helper", displayName: "Helper")],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: nowMs,
                orcaAppInstalled: true
            )
        )
        #expect(installedWaitingZh.orcaCard?.detected == true)
        #expect(installedWaitingZh.orcaCard?.statusText == "已检测到 · 未接入")

        var installedWaitingEn = SettingsViewState()
        SettingsReducer.reduce(
            state: &installedWaitingEn,
            action: .syncData(
                snapshot: uninstalledSnap,
                config: StageConfig(languageOverride: .en),
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: nowMs,
                orcaAppInstalled: true
            )
        )
        #expect(installedWaitingEn.orcaCard?.detected == true)
        #expect(installedWaitingEn.orcaCard?.statusText == "Detected · not connected")

        // 3a. Connected with verified handshake
        var connectedState = SettingsViewState()
        let connectedOrca = makeHarnessSnapshot(
            .orca,
            detected: true,
            state: .connected,
            handshakeMs: nowMs - 60_000,
            namedBots: []
        )
        let connectedSnap = makeSnapshot(harnesses: seven + [connectedOrca])
        SettingsReducer.reduce(
            state: &connectedState,
            action: .syncData(
                snapshot: connectedSnap,
                config: StageConfig(languageOverride: .en),
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: nowMs,
                orcaAppInstalled: true
            )
        )
        #expect(connectedState.orcaCard?.statusText == "Connected · 1m ago")

        // 3b. Active Orca sessions without hook handshake ID
        var activeSessionsState = SettingsViewState()
        let activeOrca = HarnessSnapshot(
            harness: .orca,
            displayName: "Orca",
            detected: true,
            connection: HarnessConnectionSnapshot(state: .notConnected),
            urgency: .working,
            activeSessionCount: 2,
            badgeCount: 2,
            assignedPetPackId: "__procedural__:orca",
            assignedPetName: "Orca",
            isProcedural: true
        )
        let activeSnap = makeSnapshot(harnesses: seven + [activeOrca], language: .zh)
        SettingsReducer.reduce(
            state: &activeSessionsState,
            action: .syncData(
                snapshot: activeSnap,
                config: zhConfig,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: nowMs,
                orcaAppInstalled: true
            )
        )
        #expect(activeSessionsState.orcaCard?.statusText == "已接入 · 2 个活跃会话")
    }

    @Test("HarnessAppIconCatalog resolves installed bundles, rejects CLI misattribution, and falls back to SF Symbols")
    func testHarnessAppIconCatalogResolution() {
        let locator = StubAppLocator(
            bundleURLs: [
                "com.stablyai.orca": URL(fileURLWithPath: "/Applications/Orca.app"),
                "com.openai.codex": URL(fileURLWithPath: "/Applications/ChatGPT.app"),
                "com.deepseek.dsh": URL(fileURLWithPath: "/Applications/DeepSeek Harness.app"),
                "com.google.antigravity": URL(fileURLWithPath: "/Applications/Antigravity.app"),
                "com.anthropic.claudefordesktop": URL(fileURLWithPath: "/usr/local/bin/claude") // non-.app rejected
            ],
            existingPaths: [
                "/Applications/Orca.app",
                "/Applications/ChatGPT.app",
                "/Applications/DeepSeek Harness.app",
                "/Applications/Antigravity.app",
                "/Applications/Gemini.app",
                "/usr/local/bin/claude"
            ]
        )

        #expect(HarnessAppIconCatalog.resolve(for: .orca, locator: locator) == .nativeApp(path: "/Applications/Orca.app", bundleId: "com.stablyai.orca"))
        #expect(HarnessAppIconCatalog.resolve(for: .codex, locator: locator) == .nativeApp(path: "/Applications/ChatGPT.app", bundleId: "com.openai.codex"))
        #expect(HarnessAppIconCatalog.resolve(for: .deepseekHarness, locator: locator) == .nativeApp(path: "/Applications/DeepSeek Harness.app", bundleId: "com.deepseek.dsh"))
        #expect(HarnessAppIconCatalog.resolve(for: .antigravity, locator: locator) == .nativeApp(path: "/Applications/Antigravity.app", bundleId: "com.google.antigravity"))
        #expect(HarnessAppIconCatalog.resolve(for: .claudeCode, locator: locator) == .fallbackSymbol(systemName: "terminal"))
        #expect(HarnessAppIconCatalog.resolve(for: .cursor, locator: locator) == .fallbackSymbol(systemName: "chevron.left.forwardslash.chevron.right"))
        // Even with /Applications/Gemini.app installed, Gemini CLI must never match it.
        #expect(HarnessAppIconCatalog.resolve(for: .geminiCLI, locator: locator) == .fallbackSymbol(systemName: "terminal"))
        #expect(HarnessAppIconCatalog.resolve(for: .openCode, locator: locator) == .fallbackSymbol(systemName: "terminal"))
        #expect(HarnessAppIconCatalog.isAppInstalled(for: .orca, locator: locator) == true)
        #expect(HarnessAppIconCatalog.isAppInstalled(for: .geminiCLI, locator: locator) == false)

        // Every non-Paseo harness (including external) has a distinct pure-SwiftUI fallback icon;
        // `.paseo` intentionally reuses `.external` in Phase 1 to keep SettingsWindow.swift untouched.
        let nonPaseoFallbackIcons = HarnessID.allCases
            .filter { !$0.isPaseo }
            .map { HarnessAppIconCatalog.fallbackIcon(for: $0) }
        #expect(Set(nonPaseoFallbackIcons).count == nonPaseoFallbackIcons.count)
        #expect(HarnessAppIconCatalog.fallbackIcon(for: .paseo) == .external)
        #expect(HarnessAppIconCatalog.fallbackIcon(for: .claudeCode) == .claudeCode)
        #expect(HarnessAppIconCatalog.fallbackIcon(for: .cursor) == .cursor)
        #expect(HarnessAppIconCatalog.fallbackIcon(for: .geminiCLI) == .geminiCLI)
        #expect(HarnessAppIconCatalog.fallbackIcon(for: .openCode) == .openCode)
        #expect(HarnessAppIconCatalog.fallbackIcon(for: .orca) == .orca)
    }

    @Test("HarnessCardViewState.cardInlineHint gates Codex and DSH hints to actionable states while keeping preview bridgeNote intact")
    func testCardInlineHintGating() {
        let nowMs: Int64 = 1_766_180_000_000
        let sevenBase = HarnessID.sevenTools.map { makeHarnessSnapshot($0) }

        func syncCards(language: StageLanguage, statuses: [HarnessID: HookToolStatus]) -> [HarnessCardViewState] {
            var state = SettingsViewState()
            SettingsReducer.reduce(
                state: &state,
                action: .syncData(
                    snapshot: makeSnapshot(harnesses: sevenBase, language: language),
                    config: StageConfig(languageOverride: language),
                    configRevision: nil,
                    configError: nil,
                    statuses: statuses,
                    skinInfoByHarness: [:],
                    proxyBots: [],
                    ttsCommandTrusted: false,
                    launchAtLoginState: .disabled,
                    nowMs: nowMs
                )
            )
            return state.harnessCards
        }

        // 1. Codex: notConnected -> nil; pendingHandshake -> codexTrustHint (.en & .zh)
        let codexNotConnected = HookToolStatus(
            harness: .codex,
            detected: true,
            configPathDisplay: "~/.codex/hooks.json",
            configExists: false,
            configInstalled: false,
            hookEntries: 0,
            requiresHookTrustStep: true,
            connection: HarnessConnectionSnapshot(state: .notConnected)
        )
        let codexPending = HookToolStatus(
            harness: .codex,
            detected: true,
            configPathDisplay: "~/.codex/hooks.json",
            configExists: true,
            configInstalled: true,
            hookEntries: 5,
            requiresHookTrustStep: true,
            connection: HarnessConnectionSnapshot(state: .pendingHandshake, connectionId: "conn_codex", hookWrittenAtMs: nowMs - 1000)
        )
        #expect(syncCards(language: .en, statuses: [.codex: codexNotConnected]).first { $0.harness == .codex }?.cardInlineHint == nil)
        #expect(syncCards(language: .zh, statuses: [.codex: codexNotConnected]).first { $0.harness == .codex }?.cardInlineHint == nil)
        #expect(syncCards(language: .en, statuses: [.codex: codexPending]).first { $0.harness == .codex }?.cardInlineHint == SettingsStrings.codexTrustHint(.en))
        #expect(syncCards(language: .zh, statuses: [.codex: codexPending]).first { $0.harness == .codex }?.cardInlineHint == SettingsStrings.codexTrustHint(.zh))

        // 2. DSH: detected, not installed, notConnected, bridgeDetected=false -> bridgeNote kept, cardInlineHint nil
        let dshDetectedUnconnected = HookToolStatus(
            harness: .deepseekHarness,
            detected: true,
            configPathDisplay: "~/.dsh/hooks.json",
            configExists: false,
            configInstalled: false,
            hookEntries: 0,
            bridgeDetected: false,
            connection: HarnessConnectionSnapshot(state: .notConnected)
        )
        let dshUnconnectedCardsEn = syncCards(language: .en, statuses: [.deepseekHarness: dshDetectedUnconnected])
        let dshUnconnectedEn = dshUnconnectedCardsEn.first { $0.harness == .deepseekHarness }
        #expect(dshUnconnectedEn?.bridgeNote?.contains("@deepseek-ai/dsh-hooks-codex") == true)
        #expect(dshUnconnectedEn?.cardInlineHint == nil)

        // 3. DSH: configInstalled=true / pendingHandshake / error with bridgeDetected=false -> dshBridgeMissingHint (.en & .zh)
        let dshCases: [HookToolStatus] = [
            HookToolStatus(
                harness: .deepseekHarness,
                detected: true,
                configPathDisplay: "~/.dsh/hooks.json",
                configExists: true,
                configInstalled: true,
                hookEntries: 4,
                bridgeDetected: false,
                connection: HarnessConnectionSnapshot(state: .notConnected)
            ),
            HookToolStatus(
                harness: .deepseekHarness,
                detected: true,
                configPathDisplay: "~/.dsh/hooks.json",
                configExists: true,
                configInstalled: false,
                hookEntries: 4,
                bridgeDetected: false,
                connection: HarnessConnectionSnapshot(state: .pendingHandshake, connectionId: "conn_dsh", hookWrittenAtMs: nowMs - 1000)
            ),
            HookToolStatus(
                harness: .deepseekHarness,
                detected: true,
                configPathDisplay: "~/.dsh/hooks.json",
                configExists: true,
                configInstalled: false,
                hookEntries: 0,
                bridgeDetected: false,
                connection: HarnessConnectionSnapshot(state: .error, note: "conflict", errorCode: "config_conflict")
            )
        ]
        for status in dshCases {
            #expect(syncCards(language: .en, statuses: [.deepseekHarness: status]).first { $0.harness == .deepseekHarness }?.cardInlineHint == SettingsStrings.dshBridgeMissingHint(.en))
            #expect(syncCards(language: .zh, statuses: [.deepseekHarness: status]).first { $0.harness == .deepseekHarness }?.cardInlineHint == SettingsStrings.dshBridgeMissingHint(.zh))
        }

        // 4. DSH: pendingHandshake with bridgeDetected=true -> nil; verified handshake with bridgeDetected=false or nil -> nil
        let dshBridgePresent = HookToolStatus(
            harness: .deepseekHarness,
            detected: true,
            configPathDisplay: "~/.dsh/hooks.json",
            configExists: true,
            configInstalled: true,
            hookEntries: 4,
            bridgeDetected: true,
            connection: HarnessConnectionSnapshot(state: .pendingHandshake, connectionId: "conn_dsh_ok", hookWrittenAtMs: nowMs - 1000)
        )
        #expect(syncCards(language: .en, statuses: [.deepseekHarness: dshBridgePresent]).first { $0.harness == .deepseekHarness }?.cardInlineHint == nil)
        #expect(syncCards(language: .zh, statuses: [.deepseekHarness: dshBridgePresent]).first { $0.harness == .deepseekHarness }?.cardInlineHint == nil)

        for bridgeFlag: Bool? in [false, nil] {
            let dshVerified = HookToolStatus(
                harness: .deepseekHarness,
                detected: true,
                configPathDisplay: "~/.dsh/hooks.json",
                configExists: true,
                configInstalled: true,
                hookEntries: 4,
                bridgeDetected: bridgeFlag,
                connection: HarnessConnectionSnapshot(
                    state: .connected,
                    connectionId: "conn_dsh_live",
                    hookWrittenAtMs: nowMs - 2000,
                    lastHandshakeAtMs: nowMs - 1000,
                    lastEventAtMs: nowMs - 500
                )
            )
            #expect(syncCards(language: .en, statuses: [.deepseekHarness: dshVerified]).first { $0.harness == .deepseekHarness }?.cardInlineHint == nil)
            #expect(syncCards(language: .zh, statuses: [.deepseekHarness: dshVerified]).first { $0.harness == .deepseekHarness }?.cardInlineHint == nil)
        }

        // 4b. DSH: pendingHandshake with bridgeDetected=nil -> dshBridgeMissingHint (.en & .zh)
        let dshBridgeNil = HookToolStatus(
            harness: .deepseekHarness,
            detected: true,
            configPathDisplay: "~/.dsh/hooks.json",
            configExists: true,
            configInstalled: true,
            hookEntries: 4,
            bridgeDetected: nil,
            connection: HarnessConnectionSnapshot(state: .pendingHandshake, connectionId: "conn_dsh_nil", hookWrittenAtMs: nowMs - 1000)
        )
        #expect(syncCards(language: .en, statuses: [.deepseekHarness: dshBridgeNil]).first { $0.harness == .deepseekHarness }?.cardInlineHint == SettingsStrings.dshBridgeMissingHint(.en))
        #expect(syncCards(language: .zh, statuses: [.deepseekHarness: dshBridgeNil]).first { $0.harness == .deepseekHarness }?.cardInlineHint == SettingsStrings.dshBridgeMissingHint(.zh))

        // 5. Other 5 tools -> nil even when pendingHandshake
        for harness in HarnessID.sevenTools where harness != .codex && harness != .deepseekHarness {
            let pending = HookToolStatus(
                harness: harness,
                detected: true,
                configPathDisplay: "~/.tool/config.json",
                configExists: true,
                configInstalled: true,
                hookEntries: 2,
                bridgeDetected: false,
                connection: HarnessConnectionSnapshot(state: .pendingHandshake, connectionId: "conn_\(harness.rawValue)", hookWrittenAtMs: nowMs - 1000)
            )
            #expect(syncCards(language: .en, statuses: [harness: pending]).first { $0.harness == harness }?.cardInlineHint == nil)
            #expect(syncCards(language: .zh, statuses: [harness: pending]).first { $0.harness == harness }?.cardInlineHint == nil)
        }
    }

    // MARK: - Orca Roster UI Wiring & Skin Picker Live Preview / Save / Cancel

    @Test("OrcaCardViewState.roster exposes full injected roster without chat sessions and sanitizes raw labels")
    func testOrcaRosterUIWiringAndSanitization() {
        let nowMs: Int64 = 1_766_180_000_000
        let seven = HarnessID.sevenTools.map { makeHarnessSnapshot($0) }
        let snapshot = makeSnapshot(harnesses: seven, language: .zh)
        let roster: [OrcaBotRosterItem] = (1...9).map { idx in
            OrcaBotRosterItem(
                botId: "bot-\(idx)",
                displayName: "Bot \(idx)",
                accentColorHex: "#6C9BD2",
                selectedPetPackId: idx == 1 ? "model:aurora-cat" : (idx == 3 ? "missing-pack" : nil),
                assignedPetPackId: idx == 1 ? "aurora-cat" : "__procedural__",
                assignedSelectionId: idx == 1 ? "model:aurora-cat" : "procedural:orca:bot-\(idx)",
                assignedPetName: idx == 1 ? "Aurora Cat" : "__procedural__",
                isProcedural: idx != 1,
                isActive: idx == 2,
                urgency: idx == 2 ? .working : .idle,
                activeSessionCount: idx == 2 ? 1 : 0,
                isSelectedPackMissing: idx == 3,
                source: "filesystem"
            )
        }

        var state = SettingsViewState()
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
                nowMs: nowMs,
                orcaAppInstalled: false,
                orcaBotRoster: roster
            )
        )

        #expect(state.orcaCard != nil)
        #expect(state.orcaCard?.roster.count == 9)
        #expect(state.orcaCard?.roster[0].entityId == "orca:bot-1")
        #expect(state.orcaCard?.roster[1].isActive == true)
        #expect(state.orcaCard?.roster[2].isSelectedPackMissing == true)
        #expect(state.orcaCard?.roster[8].isActive == false)
        #expect(SettingsStrings.sanitizeSkinDisplayName("__procedural__", isProcedural: false, lang: .zh) == SettingsStrings.builtInPixelLabel(.zh))
        #expect(SettingsStrings.sanitizeSkinDisplayName("Alpha (Built-in Pixel)", isProcedural: true, lang: .en) == SettingsStrings.builtInPixelLabel(.en))
        #expect(SettingsStrings.orcaBotMissingPackHint(fallbackName: "内置像素", lang: .zh) == "原形象已移除 · 当前 内置像素")
        #expect(SettingsStrings.orcaBotCount(9, lang: .zh) == "9 个 Bot")
        #expect(SettingsStrings.orcaBotCount(9, lang: .en) == "9 bots")
    }

    @Test("Orca bot skin picker uses buildOrcaBotSkinOptions, previews without saving, reverts on Cancel/Esc, and commits on Save")
    func testOrcaBotSkinPickerPreviewSaveAndCancelLifecycle() {
        let nowMs: Int64 = 1_766_180_000_000
        let target = PetTarget.orcaBot(botId: "helper-b")
        let descriptors = [
            SettingsSkinDescriptor(
                id: "model:aurora-cat",
                displayName: "Aurora Cat",
                isPreinstalled: true,
                preinstalledHarness: nil,
                modelAssetId: "aurora-cat"
            ),
            SettingsSkinDescriptor(
                id: "user-fox",
                displayName: "Starlit Fox",
                isPreinstalled: false,
                preinstalledHarness: nil,
                modelAssetId: nil
            )
        ]
        let options = SettingsReducer.buildOrcaBotSkinOptions(
            selectedPackId: "model:aurora-cat",
            autoResolvedPetName: "__procedural__",
            discoveredPacks: descriptors,
            language: .zh
        )

        var state = SettingsViewState()
        let seven = HarnessID.sevenTools.map { makeHarnessSnapshot($0) }
        let roster = [
            OrcaBotRosterItem(
                botId: "helper-b",
                displayName: "Helper B",
                accentColorHex: "#6C9BD2",
                selectedPetPackId: "model:aurora-cat",
                assignedPetPackId: "aurora-cat",
                assignedSelectionId: "model:aurora-cat",
                assignedPetName: "Aurora Cat",
                isProcedural: false
            )
        ]
        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: makeSnapshot(harnesses: seven, language: .zh),
                config: .default,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: nowMs,
                orcaAppInstalled: true,
                orcaBotRoster: roster
            )
        )

        let openEffects = SettingsReducer.reduce(
            state: &state,
            action: .openOrcaBotSkinPicker(
                botId: "orca:helper-b",
                displayName: "Helper B",
                selectedPackId: "model:aurora-cat",
                options: options
            )
        )
        #expect(openEffects.isEmpty)
        #expect(state.skinPicker?.target == target)
        #expect(state.skinPicker?.orcaBotId == "helper-b")
        #expect(state.skinPicker?.hasChanged == false)
        #expect(state.skinPicker?.autoResolvedPetName == SettingsStrings.builtInPixelLabel(.zh))
        #expect(state.skinOptions.first(where: { $0.packIdForIntent == "model:aurora-cat" })?.isSelected == true)

        // Click option -> emits previewSkin WITHOUT committing or closing.
        let previewEffects = SettingsReducer.reduce(state: &state, action: .previewSkinOption(packId: "user-fox"))
        #expect(previewEffects == [.previewSkin(target: target, packId: "user-fox")])
        #expect(state.skinPicker != nil)
        #expect(state.skinPicker?.hasChanged == true)
        #expect(state.skinOptions.first(where: { $0.packIdForIntent == "user-fox" })?.isSelected == true)

        // Background syncData while dirty must NOT overwrite draft selection.
        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: makeSnapshot(harnesses: seven, language: .zh),
                config: .default,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: nowMs + 1000,
                orcaAppInstalled: true,
                orcaBotRoster: roster
            )
        )
        #expect(state.skinPicker?.draftPackId == "user-fox")
        #expect(state.skinOptions.first(where: { $0.packIdForIntent == "user-fox" })?.isSelected == true)

        // Cancel reverts preview back to originalPackId without committing.
        let cancelEffects = SettingsReducer.reduce(state: &state, action: .cancelSkinPicker)
        #expect(cancelEffects == [.cancelSkinPreview(target: target, restorePackId: "model:aurora-cat")])
        #expect(state.skinPicker == nil)

        // Unchanged Save releases preview without redundant commitSkin.
        SettingsReducer.reduce(
            state: &state,
            action: .openOrcaBotSkinPicker(
                botId: "helper-b",
                displayName: "Helper B",
                selectedPackId: "model:aurora-cat",
                options: options
            )
        )
        let unchangedSave = SettingsReducer.reduce(state: &state, action: .confirmSkinPicker)
        #expect(unchangedSave == [.cancelSkinPreview(target: target, restorePackId: "model:aurora-cat")])
        #expect(state.skinPicker == nil)

        // Save Auto (nil) commits nil; failure keeps sheet open with redacted error; success closes cleanly.
        SettingsReducer.reduce(
            state: &state,
            action: .openOrcaBotSkinPicker(
                botId: "helper-b",
                displayName: "Helper B",
                selectedPackId: "model:aurora-cat",
                options: options
            )
        )
        let autoPreview = SettingsReducer.reduce(state: &state, action: .previewSkinOption(packId: nil))
        #expect(autoPreview == [.previewSkin(target: target, packId: nil)])
        let commitEffects = SettingsReducer.reduce(state: &state, action: .confirmSkinPicker)
        #expect(commitEffects == [.commitSkin(target: target, packId: nil)])
        #expect(state.skinPicker?.isSaving == true)

        SettingsReducer.reduce(state: &state, action: .skinSaveFailed(message: "Failed writing /Users/alice/.config/orca-pet-stage/config.json"))
        #expect(state.skinPicker != nil)
        #expect(state.skinPicker?.isSaving == false)
        #expect(state.skinPicker?.errorMessage?.contains("/Users/alice") == false)

        SettingsReducer.reduce(state: &state, action: .skinSaveSucceeded(target: target, packId: nil))
        #expect(state.skinPicker == nil)
        #expect(state.actionErrorMessage == nil)
    }

    @Test("closeSkinPicker reverts any active preview safely")
    func testCloseSkinPickerRevertsPreview() {
        var state = SettingsViewState()
        let descriptors = [
            SettingsSkinDescriptor(id: "user-fox", displayName: "Starlit Fox", isPreinstalled: false)
        ]
        SettingsReducer.reduce(state: &state, action: .openSkinPicker(harness: .codex, options: descriptors))
        SettingsReducer.reduce(state: &state, action: .previewSkinOption(packId: "user-fox"))
        let closeEffects = SettingsReducer.reduce(state: &state, action: .closeSkinPicker)
        #expect(closeEffects == [.cancelSkinPreview(target: .harness(.codex), restorePackId: nil)])
        #expect(state.skinPicker == nil)
    }

    @Test("BubbleStyle resolves uniformly to .orange in SettingsReducer even when legacy .default config is supplied")
    func testBubbleStyleReducerSyncAndStrings() {
        let seven = HarnessID.sevenTools.map { makeHarnessSnapshot($0) }
        var state = SettingsViewState()
        #expect(state.bubbleStyle == .orange)

        var cfg = StageConfig.default
        cfg.bubbleStyle = .orange

        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: makeSnapshot(harnesses: seven, language: .en),
                config: cfg,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_766_180_000_000,
                orcaAppInstalled: false,
                orcaBotRoster: []
            )
        )
        #expect(state.orcaCard == nil)
        #expect(state.bubbleStyle == .orange)

        cfg.bubbleStyle = .default
        #expect(cfg.bubbleStyle == .orange)
        SettingsReducer.reduce(
            state: &state,
            action: .syncData(
                snapshot: makeSnapshot(harnesses: seven, language: .zh),
                config: cfg,
                configRevision: nil,
                configError: nil,
                statuses: [:],
                skinInfoByHarness: [:],
                proxyBots: [],
                ttsCommandTrusted: false,
                launchAtLoginState: .disabled,
                nowMs: 1_766_180_001_000,
                orcaAppInstalled: false,
                orcaBotRoster: []
            )
        )
        #expect(state.orcaCard == nil)
        #expect(state.bubbleStyle == .orange)
    }

    @Test("Launch-at-login notFound copy distinguishes packaged .app bundle from bare binary")
    func testLaunchAtLoginNotFoundCopyDistinguishesAppBundle() {
        let zhBundle = SettingsStrings.launchAtLoginNotFound(.zh, isAppBundle: true)
        let zhBinary = SettingsStrings.launchAtLoginNotFound(.zh, isAppBundle: false)
        #expect(!zhBundle.contains("未从 .app 包启动"))
        #expect(zhBinary.contains("未从 .app 包启动"))

        let enBundle = SettingsStrings.launchAtLoginNotFound(.en, isAppBundle: true)
        let enBinary = SettingsStrings.launchAtLoginNotFound(.en, isAppBundle: false)
        #expect(enBundle.contains("Applications"))
        #expect(enBinary.contains("Run from the installed .app bundle"))
    }
}
