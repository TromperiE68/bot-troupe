import Foundation

// MARK: - Stable Managed Pack Identity

/// Stable identity of one user-imported pack directory under the managed pets root.
/// Identity is anchored to the canonical directory + device/inode + manifest digest so two packs
/// with the same manifest id or display name can never be confused.
public struct ManagedPetPackIdentity: Equatable, Hashable, Sendable {
    public let canonicalRootPath: String
    public let directoryName: String
    public let canonicalPath: String
    public let device: UInt64
    public let inode: UInt64
    public let packId: String
    public let selectionId: String
    public let manifestSHA256: String

    public init(
        canonicalRootPath: String,
        directoryName: String,
        canonicalPath: String,
        device: UInt64,
        inode: UInt64,
        packId: String,
        selectionId: String,
        manifestSHA256: String
    ) {
        self.canonicalRootPath = canonicalRootPath
        self.directoryName = directoryName
        self.canonicalPath = canonicalPath
        self.device = device
        self.inode = inode
        self.packId = packId
        self.selectionId = selectionId
        self.manifestSHA256 = manifestSHA256
    }

    public var stableID: String { "managed|\(canonicalPath)" }
}

/// One concrete `botPets` entry that truly resolves to a pack (or is ambiguous).
public struct ManagedPetPackBinding: Equatable, Hashable, Sendable {
    public let rawKey: String
    public let canonicalEntityId: String
    public let displayName: String
    public let rawValue: String
    public let resolvedCanonicalPath: String?
    public let isAmbiguous: Bool

    public init(
        rawKey: String,
        canonicalEntityId: String,
        displayName: String,
        rawValue: String,
        resolvedCanonicalPath: String? = nil,
        isAmbiguous: Bool = false
    ) {
        self.rawKey = rawKey
        self.canonicalEntityId = canonicalEntityId
        self.displayName = displayName
        self.rawValue = rawValue
        self.resolvedCanonicalPath = resolvedCanonicalPath
        self.isAmbiguous = isAmbiguous
    }
}

public struct PetPackBindingResolution: Equatable, Sendable {
    public let rawKey: String
    public let canonicalEntityId: String
    public let displayName: String
    public let rawValue: String
    public let resolvedCanonicalPath: String?
    public let isAmbiguous: Bool
    public let candidateCount: Int
    public let candidateUserCanonicalPaths: [String]

    public init(
        rawKey: String,
        canonicalEntityId: String,
        displayName: String,
        rawValue: String,
        resolvedCanonicalPath: String?,
        isAmbiguous: Bool,
        candidateUserCanonicalPaths: [String],
        candidateCount: Int? = nil
    ) {
        self.rawKey = rawKey
        self.canonicalEntityId = canonicalEntityId
        self.displayName = displayName
        self.rawValue = rawValue
        self.resolvedCanonicalPath = resolvedCanonicalPath
        self.isAmbiguous = isAmbiguous
        self.candidateUserCanonicalPaths = candidateUserCanonicalPaths
        self.candidateCount = candidateCount
            ?? (isAmbiguous ? max(2, candidateUserCanonicalPaths.count) : candidateUserCanonicalPaths.count)
    }

    public func binding() -> ManagedPetPackBinding {
        ManagedPetPackBinding(
            rawKey: rawKey,
            canonicalEntityId: canonicalEntityId,
            displayName: displayName,
            rawValue: rawValue,
            resolvedCanonicalPath: resolvedCanonicalPath,
            isAmbiguous: isAmbiguous
        )
    }
}

/// Resolves every persisted `botPets` entry (tools, online/offline Orca bots, and legacy aliases)
/// through the same `PetResolver` used by the Stage. Never matches by display name or fuzzy id.
public enum PetPackBindingResolver {
    public static func resolve(
        resolver: PetResolver,
        config: StageConfig,
        botRegistry: BotRegistry
    ) -> [PetPackBindingResolution] {
        let discovery = resolver.discovery
        var out: [PetPackBindingResolution] = []
        for rawKey in config.botPets.keys.sorted() {
            guard let rawValue = config.botPets[rawKey]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawValue.isEmpty else {
                continue
            }

            let resolvedPack: LoadedPetPack?
            let canonicalEntityId: String
            let displayName: String

            if let harness = HarnessIdNormalizer.normalize(rawKey), harness.isFirstClass {
                var single = config
                single.botPets = [rawKey: rawValue]
                resolvedPack = resolver.resolveHarness(
                    for: harness,
                    config: single,
                    orcaBotRegistry: botRegistry
                ).pack
                canonicalEntityId = harness.rawValue
                displayName = harness.displayName
            } else if let slug = canonicalOrcaSlug(forRawKey: rawKey) {
                let entityId = "\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"
                var single = config
                single.botPets = [rawKey: rawValue]
                let profile = botRegistry.profile(for: entityId, config: single)
                resolvedPack = resolver.resolveOrcaBot(for: profile, config: single).pack
                canonicalEntityId = entityId
                displayName = profile.displayName
            } else {
                // Unknown/legacy key that is not a real harness or bot slug: keep visible as unresolved.
                resolvedPack = nil
                canonicalEntityId = rawKey
                displayName = rawKey
            }

            let candidates = candidateMatches(
                rawValue: rawValue,
                discovery: discovery,
                resolvedPack: resolvedPack
            )
            let resolvedPath = resolvedPack.flatMap { userCanonicalPath(for: $0) }
            let isAmbiguous = candidates.count > 1
            out.append(
                PetPackBindingResolution(
                    rawKey: rawKey,
                    canonicalEntityId: canonicalEntityId,
                    displayName: displayName,
                    rawValue: rawValue,
                    resolvedCanonicalPath: resolvedPath,
                    isAmbiguous: isAmbiguous,
                    candidateUserCanonicalPaths: candidates.userPaths,
                    candidateCount: candidates.count
                )
            )
        }
        return out
    }

    /// Candidate identity set across user, model and preinstalled packs. Non-managed candidates
    /// still count toward ambiguity (they are never dropped with `compactMap`), while only user
    /// canonical paths are exposed for row-level targeting.
    private static func candidateMatches(
        rawValue: String,
        discovery: PetDiscoveryResult,
        resolvedPack: LoadedPetPack?
    ) -> (count: Int, userPaths: [String]) {
        let query = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.lowercased() != PetResolver.proceduralPackToken else {
            return (0, [])
        }
        let lower = query.lowercased()
        let stripped = lower.hasSuffix(".codex-pet")
            ? String(lower.dropLast(".codex-pet".count))
            : lower

        var identityKeys = Set<String>()
        var userPaths = Set<String>()
        func add(_ pack: LoadedPetPack) {
            if let userPath = userCanonicalPath(for: pack) {
                identityKeys.insert("user|\(userPath)")
                userPaths.insert(userPath)
            } else {
                identityKeys.insert("nonuser|\(pack.source)|\(pack.id)|\(pack.selectionId)")
            }
        }

        for pack in discovery.userPacks {
            let packIdLower = pack.id.lowercased()
            let dirLower = pack.directoryName.lowercased()
            let dirStripped = dirLower.hasSuffix(".codex-pet")
                ? String(dirLower.dropLast(".codex-pet".count))
                : dirLower
            if packIdLower == lower
                || dirLower == lower
                || dirStripped == stripped
                || pack.bundlePath == query {
                add(pack)
            }
        }

        if lower.hasPrefix(PetResolver.modelPackPrefix) {
            let assetId = String(lower.dropFirst(PetResolver.modelPackPrefix.count))
            if let pack = discovery.modelPacksByAssetId[assetId] {
                add(pack)
            }
        } else {
            if let pack = discovery.modelPacksByAssetId[lower] {
                add(pack)
            }
            for pack in discovery.modelPacks where pack.id.lowercased() == lower {
                add(pack)
            }
        }

        let preinstalledQuery = lower.hasPrefix(PetResolver.preinstalledPrefix)
            ? String(lower.dropFirst(PetResolver.preinstalledPrefix.count))
            : lower
        if let harness = HarnessIdNormalizer.normalize(preinstalledQuery),
           let pack = discovery.preinstalledByHarness[harness] {
            add(pack)
        }
        for pack in discovery.preinstalledPacks where pack.id.lowercased() == lower {
            add(pack)
        }

        if let resolvedPack, !resolvedPack.isProcedural {
            add(resolvedPack)
        }
        return (identityKeys.count, userPaths.sorted())
    }

    private static func canonicalOrcaSlug(forRawKey rawKey: String) -> String? {
        if let slug = HarnessIdNormalizer.orcaNamedBotSlug(from: rawKey) {
            return slug
        }
        guard !HarnessIdNormalizer.isHarnessOrAlias(rawKey),
              let slug = BotIdNormalizer.canonicalOrcaBotSlug(from: rawKey),
              BotRegistry.isPersistable(botId: slug),
              !BotIdNormalizer.isGroupBotSlug(slug) else {
            return nil
        }
        return slug
    }

    public static func userCanonicalPath(for pack: LoadedPetPack) -> String? {
        guard pack.source == .userDirectory else { return nil }
        return PetAssetLoader.canonicalFilesystemPath(pack.bundlePath)
    }
}

// MARK: - Deletion Plan, Outcome & Injectable Transaction Service

public struct ManagedPetPackDeletionPlan: Equatable, Sendable {
    public let identity: ManagedPetPackIdentity
    public let bindings: [ManagedPetPackBinding]
    public let matchingPackIds: Set<String>

    public init(
        identity: ManagedPetPackIdentity,
        bindings: [ManagedPetPackBinding],
        matchingPackIds: Set<String>
    ) {
        self.identity = identity
        self.bindings = bindings
        self.matchingPackIds = matchingPackIds
    }

    public var stableID: String { identity.stableID }
}

public struct ManagedPetPackDeletionOutcome: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case movedToTrash(clearedEntityIds: [String], trashedPath: String?)
        case rolledBack(reason: String, trashedPath: String?)
        case recoveryRequired(reason: String, recoveryHint: String, trashedPath: String?)
        case recoveryLocationUnconfirmed(reason: String)
        case rejected(reason: String)
    }

    public let status: Status
    public let deleteResult: PetPackDeleteResult?
    public let configWriteResult: ConfigWriteResult?
    public let clearedEntityIds: [String]

    public var succeeded: Bool {
        if case .movedToTrash = status { return true }
        return false
    }

    public init(
        status: Status,
        deleteResult: PetPackDeleteResult? = nil,
        configWriteResult: ConfigWriteResult? = nil,
        clearedEntityIds: [String] = []
    ) {
        self.status = status
        self.deleteResult = deleteResult
        self.configWriteResult = configWriteResult
        self.clearedEntityIds = clearedEntityIds
    }
}

/// Serializes one pack deletion: snapshot/revision pre-check -> lock + re-verify + system Trash ->
/// CAS config write -> compensating restore from Trash on failure. The trash function is injectable so
/// isolated tests can use a fake Trash and never touch the real user Trash.
public final class ManagedPetPackDeletionService: @unchecked Sendable {
    public typealias ConfigUpdater = @Sendable (
        _ store: ConfigStore,
        _ expectation: RevisionExpectation,
        _ bindings: [ManagedPetPackBinding]
    ) throws -> ConfigWriteResult

    private let configStore: ConfigStore
    private let managedRootURL: URL
    private enum TrashSink {
        case directoryProvider(@Sendable (URL) -> URL?)
        case legacyHook(@Sendable (URL) throws -> URL?)
    }
    private let trashSink: TrashSink
    private let configUpdater: ConfigUpdater

    public init(
        configStore: ConfigStore,
        managedRootURL: URL,
        trashItem: @escaping @Sendable (URL) throws -> URL?,
        configUpdater: ConfigUpdater? = nil
    ) {
        self.configStore = configStore
        self.managedRootURL = managedRootURL
        self.trashSink = .legacyHook(trashItem)
        self.configUpdater = configUpdater ?? { store, expectation, bindings in
            try store.update(expectation: expectation) { cfg in
                cfg = cfg.clearingPetPackBindings(bindings).config
            }
        }
    }

    public init(
        configStore: ConfigStore,
        managedRootURL: URL,
        trashDirectoryProvider: @escaping @Sendable (URL) -> URL?,
        configUpdater: ConfigUpdater? = nil
    ) {
        self.configStore = configStore
        self.managedRootURL = managedRootURL
        self.trashSink = .directoryProvider(trashDirectoryProvider)
        self.configUpdater = configUpdater ?? { store, expectation, bindings in
            try store.update(expectation: expectation) { cfg in
                cfg = cfg.clearingPetPackBindings(bindings).config
            }
        }
    }

    public func execute(
        plan: ManagedPetPackDeletionPlan,
        expectedConfig: StageConfig,
        expectedRevision: FileRevision?
    ) -> ManagedPetPackDeletionOutcome {
        let current = configStore.loadResult()
        guard current.revision == expectedRevision else {
            return ManagedPetPackDeletionOutcome(status: .rejected(reason: "configuration_changed"))
        }
        guard current.config.botPets == expectedConfig.botPets else {
            return ManagedPetPackDeletionOutcome(status: .rejected(reason: "configuration_changed"))
        }
        // The snapshot version is authoritative; verify every confirmed raw binding still exists verbatim.
        for binding in plan.bindings {
            guard current.config.botPets[binding.rawKey] == binding.rawValue else {
                return ManagedPetPackDeletionOutcome(status: .rejected(reason: "bindings_changed"))
            }
        }

        let clearedPreview = current.config.clearingPetPackBindings(plan.bindings)

        let transaction: PetPackTrashTransaction
        do {
            switch trashSink {
            case .directoryProvider(let provider):
                transaction = try PetAssetLoader.trashManagedUserPackTransaction(
                    plan: plan,
                    managedRootURL: managedRootURL,
                    trashDirectoryProvider: provider
                )
            case .legacyHook(let hook):
                transaction = try PetAssetLoader.trashManagedUserPackTransaction(
                    plan: plan,
                    managedRootURL: managedRootURL,
                    trashItem: hook
                )
            }
        } catch let error as PetPackDeleteError {
            switch error {
            case .stagedPackRecoveryRequired(let path, let detail):
                return ManagedPetPackDeletionOutcome(
                    status: .recoveryRequired(
                        reason: detail,
                        recoveryHint: "verified original pack preserved at \(path)",
                        trashedPath: path
                    )
                )
            case .originalLocationUnconfirmed(let detail):
                return ManagedPetPackDeletionOutcome(
                    status: .recoveryLocationUnconfirmed(reason: detail)
                )
            default:
                return ManagedPetPackDeletionOutcome(
                    status: .rejected(reason: error.errorDescription ?? error.localizedDescription)
                )
            }
        } catch {
            let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return ManagedPetPackDeletionOutcome(status: .rejected(reason: detail))
        }
        let deleteResult = transaction.deleteResult

        do {
            let expectation: RevisionExpectation = expectedRevision.map { .matches($0) } ?? .missing
            let writeResult = try configUpdater(configStore, expectation, plan.bindings)
            return ManagedPetPackDeletionOutcome(
                status: .movedToTrash(
                    clearedEntityIds: clearedPreview.clearedEntityIds,
                    trashedPath: deleteResult.trashedPath
                ),
                deleteResult: deleteResult,
                configWriteResult: writeResult,
                clearedEntityIds: clearedPreview.clearedEntityIds
            )
        } catch {
            let writeDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            do {
                _ = try PetAssetLoader.restoreTrashedManagedPack(
                    transaction: transaction,
                    plan: plan,
                    managedRootURL: managedRootURL
                )
                return ManagedPetPackDeletionOutcome(
                    status: .rolledBack(
                        reason: writeDetail,
                        trashedPath: deleteResult.trashedPath
                    ),
                    deleteResult: deleteResult
                )
            } catch let restoreError as PetPackDeleteError {
                switch restoreError {
                case .stagedPackRecoveryRequired(let path, let detail):
                    return ManagedPetPackDeletionOutcome(
                        status: .recoveryRequired(
                            reason: writeDetail,
                            recoveryHint: detail,
                            trashedPath: path
                        ),
                        deleteResult: deleteResult
                    )
                case .originalLocationUnconfirmed(let detail):
                    return ManagedPetPackDeletionOutcome(
                        status: .recoveryLocationUnconfirmed(
                            reason: "\(writeDetail); \(detail)"
                        ),
                        deleteResult: deleteResult
                    )
                default:
                    let detail = restoreError.errorDescription ?? restoreError.localizedDescription
                    if let verified = transaction.verifiedOriginalLocation() {
                        return ManagedPetPackDeletionOutcome(
                            status: .recoveryRequired(
                                reason: writeDetail,
                                recoveryHint: detail,
                                trashedPath: verified.path
                            ),
                            deleteResult: deleteResult
                        )
                    }
                    return ManagedPetPackDeletionOutcome(
                        status: .recoveryLocationUnconfirmed(
                            reason: "\(writeDetail); \(detail)"
                        ),
                        deleteResult: deleteResult
                    )
                }
            } catch {
                let restoreDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                if let verified = transaction.verifiedOriginalLocation() {
                    return ManagedPetPackDeletionOutcome(
                        status: .recoveryRequired(
                            reason: writeDetail,
                            recoveryHint: restoreDetail,
                            trashedPath: verified.path
                        ),
                        deleteResult: deleteResult
                    )
                }
                return ManagedPetPackDeletionOutcome(
                    status: .recoveryLocationUnconfirmed(
                        reason: "\(writeDetail); \(restoreDetail)"
                    ),
                    deleteResult: deleteResult
                )
            }
        }
    }
}
