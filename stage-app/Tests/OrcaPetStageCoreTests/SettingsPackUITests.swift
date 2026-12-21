import Testing
@testable import OrcaPetStageCore

struct SettingsPackUITests {
    private func row(_ id: String, path: String, names: [String] = [], inode: UInt64 = 1) -> ManagedPetPackRow {
        ManagedPetPackRow(id: id, selectionId: "shared", displayName: "Fox", directoryName: path,
                          bundlePathDisplay: "~/pets/" + path, originKind: .managedUserImported,
                          boundBotNames: names, managedIdentity: ManagedPetPackIdentity(
                            canonicalRootPath: "/fixture", directoryName: path, canonicalPath: "/fixture/" + path,
                            device: 1, inode: inode, packId: id, selectionId: "shared", manifestSHA256: "sample"))
    }

    private func sync(_ rows: [ManagedPetPackRow]) -> SettingsUIAction {
        .syncData(snapshot: nil, config: StageConfig(languageOverride: .zh), configRevision: nil,
                  configError: nil, statuses: [:], skinInfoByHarness: [:], proxyBots: [],
                  ttsCommandTrusted: false, launchAtLoginState: .disabled, nowMs: 1, orcaAppInstalled: true,
                  managedPetPacks: rows)
    }

    @Test func independentListsAndStableSelection() {
        var state = SettingsViewState()
        func send(_ action: SettingsUIAction) { _ = SettingsReducer.reduce(state: &state, action: action) }
        let a = row("one", path: "a"), b = row("one", path: "b")
        send(sync([a, b]))
        send(.toggleOrcaExpanded)
        send(.selectTab(.advanced))
        send(.selectManagedPack(b.stableID))
        send(sync([b, a]))
        #expect(!state.orcaExpanded && state.managedPacksExpanded)
        #expect(state.selectedPackID == b.stableID)
        send(.toggleManagedPacksExpanded)
        send(.toggleOrcaExpanded)
        send(sync([row("one", path: "b", inode: 2)]))
        #expect(state.selectedPackID == nil)
        send(.selectManagedPack(b.stableID))
        send(sync([]))
        #expect(state.orcaExpanded && !state.managedPacksExpanded)
        #expect(state.selectedPackID == nil)
    }

    @Test func confirmationIsBoundToOneUnchangedRow() {
        var state = SettingsViewState()
        func send(_ action: SettingsUIAction) { _ = SettingsReducer.reduce(state: &state, action: action) }
        let a = row("one", path: "a"), b = row("one", path: "b")
        send(sync([a, b]))
        send(.selectManagedPack(a.stableID))
        send(.requestDeletePetPack(stableID: a.stableID))
        #expect(state.pendingDeletePack == a)
        send(.cancelDeletePetPack)
        #expect(state.pendingDeletePack == nil)
        send(.requestDeletePetPack(stableID: a.stableID))
        send(sync([row("one", path: "a", names: ["Demo"]), b]))
        #expect(state.pendingDeletePack == nil)
        send(sync([a, a]))
        send(.requestDeletePetPack(stableID: a.stableID))
        #expect(state.pendingDeletePack == nil)
        send(sync([a, b]))
        send(.requestDeletePetPack(stableID: a.stableID))
        send(.confirmDeletePetPack)
        send(.petPackDeleteFinished(stableID: a.stableID, clearedEntityIds: [], errorMessage: "Failed"))
        #expect(state.actionErrorMessage == "Failed")
        #expect(state.selectedPackID == a.stableID)
        send(.requestDeletePetPack(stableID: a.stableID))
        send(.confirmDeletePetPack)
        send(.petPackDeleteFinished(stableID: a.stableID, clearedEntityIds: [], errorMessage: nil))
        #expect(state.managedPetPacks == [b])
        #expect(state.selectedPackID == nil)
    }
}
