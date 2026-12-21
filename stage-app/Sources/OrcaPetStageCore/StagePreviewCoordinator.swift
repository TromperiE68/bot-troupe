import Foundation

/// Ephemeral desktop try-on request keyed by canonical `PetTarget` and installed pet pack ID.
/// Never mutates `StageConfig`, `PersistedStageState`, `SessionStore`, or `BotRegistry`.
public struct StagePetPreviewRequest: Equatable, Sendable {
    public let target: PetTarget
    public let entityId: String
    public let petPackId: String?
    public let displayName: String?
    public let durationSec: Double

    public init(
        target: PetTarget,
        petPackId: String?,
        displayName: String? = nil,
        durationSec: Double = StagePreviewCoordinator.defaultDurationSec
    ) {
        self.target = target
        self.entityId = StagePreviewCoordinator.canonicalEntityId(for: target)
        let trimmedPack = petPackId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.petPackId = (trimmedPack?.isEmpty == false) ? trimmedPack : nil
        let trimmedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.displayName = (trimmedName?.isEmpty == false) ? trimmedName : nil
        self.durationSec = StagePreviewCoordinator.clampDuration(durationSec)
    }
}

/// Active ephemeral preview snapshot owned exclusively by `StagePreviewCoordinator`.
/// `generation` increases monotonically so stale auto-expire timers from rapid switches are safe no-ops.
public struct StagePetPreviewState: Equatable, Sendable {
    public let generation: UInt64
    public let target: PetTarget
    public let entityId: String
    public let petPackId: String?
    public let displayName: String?
    public let startedAt: Double
    public let expiresAt: Double
    public let wasAlreadyOnStage: Bool

    public var isEphemeralWindow: Bool { !wasAlreadyOnStage }

    public init(
        generation: UInt64,
        target: PetTarget,
        entityId: String,
        petPackId: String?,
        displayName: String? = nil,
        startedAt: Double,
        expiresAt: Double,
        wasAlreadyOnStage: Bool
    ) {
        self.generation = generation
        self.target = target
        self.entityId = entityId
        self.petPackId = petPackId
        self.displayName = displayName
        self.startedAt = startedAt
        self.expiresAt = expiresAt
        self.wasAlreadyOnStage = wasAlreadyOnStage
    }
}

/// Pure, thread-safe state coordinator for brief desktop pet appearance try-on, cancel, and restore.
///
/// Guarantees:
/// - At most one active preview at a time: rapid switching replaces the prior preview atomically with zero leftovers.
/// - Monotonic `generation` guards auto-expiry timers against cancelling a newer preview.
/// - Pure appearance override: never edits config files, never injects fake events/messages, and never disrupts live tasks.
/// - Unified IDs aligned with `PersistedEntityKey` / `PetTarget` / `SessionStore`.
public final class StagePreviewCoordinator: @unchecked Sendable {
    public static let defaultDurationSec: Double = 4.0
    public static let minDurationSec: Double = 1.0
    public static let maxDurationSec: Double = 15.0
    /// Clean bottom offset for desktop mode & ephemeral preview sprites (avoids Orca composer inset `156pt`).
    public static let desktopBottomInsetPt: Double = 4.0

    private let lock = NSLock()
    private var nextGeneration: UInt64 = 1
    private var currentPreview: StagePetPreviewState?

    public init() {}

    public var activePreview: StagePetPreviewState? {
        lock.lock()
        defer { lock.unlock() }
        return currentPreview
    }

    public static func clampDuration(_ raw: Double) -> Double {
        guard raw.isFinite else { return defaultDurationSec }
        return min(max(raw, minDurationSec), maxDurationSec)
    }

    /// Canonical stage entity identifier matching `StageStateMachine` and `EntityKeyBridge`:
    /// - `.orcaBot(botId: "alpha")` -> `"orca:alpha"`
    /// - `.harness(.claudeCode)` -> `"claude-code"`
    public static func canonicalEntityId(for target: PetTarget) -> String {
        switch target {
        case .harness(let harness):
            return harness.rawValue
        case .orcaBot(let rawBotId):
            let stripped = HarnessIdNormalizer.orcaNamedBotSlug(from: rawBotId) ?? rawBotId
            let slug = BotIdNormalizer.normalize(stripped) ?? stripped.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return "\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"
        }
    }

    /// Resolves an arbitrary bot identifier into a canonical `PetTarget`.
    /// - `"orca:<slug>"` -> `.orcaBot(botId: "<slug>")`
    /// - Known harness ID or alias (`"claude"`, `"codex"`, `"orca"`, etc.) -> `.harness(...)`
    /// - Bare non-harness slug (`"alpha"`) -> `.orcaBot(botId: "alpha")`
    public static func resolveTarget(from rawBotId: String) -> PetTarget? {
        let trimmed = rawBotId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let orcaSlug = HarnessIdNormalizer.orcaNamedBotSlug(from: trimmed) {
            guard BotRegistry.isPersistable(botId: orcaSlug) else { return nil }
            return .orcaBot(botId: orcaSlug)
        }
        if let harness = HarnessIdNormalizer.normalize(trimmed), harness.isFirstClass {
            return .harness(harness)
        }
        if let slug = BotIdNormalizer.normalize(trimmed), BotRegistry.isPersistable(botId: slug) {
            return .orcaBot(botId: slug)
        }
        return nil
    }

    /// Converts a `BotProfile.id` (which may be `"orca:<slug>"`) into the bare `<slug>` key expected by
    /// `SessionStore`'s `SnapshotContext.orcaBotDisplayNames` / `orcaBotAccentColors` / `orcaBotAssignedPacks`.
    public static func orcaSnapshotContextKey(forProfileId profileId: String) -> String {
        HarnessIdNormalizer.orcaNamedBotSlug(from: profileId) ?? profileId
    }

    /// Builds an in-memory `StageConfig` copy applying a transient preview `petPackId` to `target`.
    /// Passing `nil` or whitespace clears any existing explicit binding in the copy so `"Auto"` previews accurately.
    public static func previewConfig(
        base: StageConfig,
        target: PetTarget,
        petPackId: String?
    ) -> StageConfig {
        let trimmed: String? = {
            guard let raw = petPackId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return nil
            }
            return raw
        }()
        switch target {
        case .harness(let harness):
            return base.settingHarnessPet(for: harness, to: trimmed)
        case .orcaBot(let rawSlug):
            return base.settingOrcaBotPet(for: rawSlug, to: trimmed)
        }
    }

    @discardableResult
    public func beginPreview(
        request: StagePetPreviewRequest,
        hasLiveStageBot: Bool,
        now: Double
    ) -> (state: StagePetPreviewState, replaced: StagePetPreviewState?) {
        lock.lock()
        defer { lock.unlock() }
        let replaced = currentPreview
        let gen = nextGeneration
        nextGeneration &+= 1
        let state = StagePetPreviewState(
            generation: gen,
            target: request.target,
            entityId: request.entityId,
            petPackId: request.petPackId,
            displayName: request.displayName,
            startedAt: now,
            expiresAt: now + request.durationSec,
            wasAlreadyOnStage: hasLiveStageBot
        )
        currentPreview = state
        return (state, replaced)
    }

    @discardableResult
    public func cancelPreview(
        target: PetTarget? = nil,
        generation: UInt64? = nil
    ) -> StagePetPreviewState? {
        lock.lock()
        defer { lock.unlock() }
        guard let active = currentPreview else { return nil }
        if let generation, active.generation != generation {
            return nil
        }
        if let target, active.entityId != Self.canonicalEntityId(for: target) {
            return nil
        }
        currentPreview = nil
        return active
    }

    @discardableResult
    public func expireIfNeeded(now: Double) -> StagePetPreviewState? {
        lock.lock()
        defer { lock.unlock() }
        guard let active = currentPreview, now >= active.expiresAt else {
            return nil
        }
        currentPreview = nil
        return active
    }

    /// Returns the active preview state if it has not expired at `now`.
    public func activePreview(at now: Double) -> StagePetPreviewState? {
        lock.lock()
        defer { lock.unlock() }
        guard let active = currentPreview else { return nil }
        if now >= active.expiresAt {
            currentPreview = nil
            return nil
        }
        return active
    }

    /// Returns `(hasOverride: true, petPackId: active.petPackId)` when `entityId` is actively previewed at `now`.
    public func overridePetPackId(for entityId: String, now: Double) -> (hasOverride: Bool, petPackId: String?) {
        lock.lock()
        defer { lock.unlock() }
        guard let active = currentPreview else { return (false, nil) }
        if now >= active.expiresAt {
            currentPreview = nil
            return (false, nil)
        }
        guard active.entityId == entityId else { return (false, nil) }
        return (true, active.petPackId)
    }

    /// Clears all preview state on teardown without side effects.
    @discardableResult
    public func reset() -> StagePetPreviewState? {
        lock.lock()
        defer { lock.unlock() }
        let removed = currentPreview
        currentPreview = nil
        return removed
    }

    /// Computes a non-overlapping stage-relative X coordinate for an ephemeral try-on preview window.
    /// Excludes `entityId` itself and preserves safe spacing from live visible bots on stage.
    public static func resolvePreviewSlotX(
        entityId: String,
        occupiedScreenCenters: [String: Double],
        stageMinX: Double,
        stageWidth: Double,
        spriteWidth: Double,
        dockEdge: DockEdge
    ) -> Double {
        var occupiedRelative: [String: Double] = [:]
        occupiedRelative.reserveCapacity(occupiedScreenCenters.count)
        for (botId, screenCenterX) in occupiedScreenCenters where botId != entityId {
            occupiedRelative[botId] = screenCenterX - stageMinX
        }
        return SlotAllocator.allocateSlot(
            for: entityId,
            occupied: occupiedRelative,
            stageWidth: stageWidth,
            spriteWidth: spriteWidth,
            dockEdge: dockEdge
        )
    }
}

public extension StageBotState {
    /// Constructs a transient, non-persisted visual bot state solely for ephemeral desktop try-on rendering.
    static func ephemeralPreview(
        botId: String,
        displayName: String,
        accentColorHex: String,
        screenCenterX: Double,
        screenBottomY: Double,
        frameIndex: Int,
        now: Double
    ) -> StageBotState {
        StageBotState(
            botId: botId,
            displayName: displayName,
            accentColorHex: accentColorHex,
            phase: .roaming,
            x: screenCenterX,
            targetX: screenCenterX,
            freeHomeX: screenCenterX,
            placement: nil,
            anchoredX: screenCenterX,
            anchoredTargetX: screenCenterX,
            anchoredY: screenBottomY,
            isDragging: false,
            dragStartedAt: nil,
            lastDropAt: nil,
            clickReactionStartedAt: nil,
            clickReactionEndsAt: nil,
            animation: .idle,
            frameIndex: frameIndex,
            frameElapsed: 0.0,
            bubble: nil,
            savedReminderBubble: nil,
            taskStartedAt: nil,
            admittedAt: now,
            phaseEnteredAt: now,
            nextStrollAt: now + 999.0,
            nextDutyWaveAt: nil,
            dutyWaveEndsAt: nil,
            activeTTSUtterance: nil,
            pendingMessage: nil,
            isSimulated: false,
            isResident: false,
            isVisibleOnStage: true,
            isEphemeralGuide: false
        )
    }
}
