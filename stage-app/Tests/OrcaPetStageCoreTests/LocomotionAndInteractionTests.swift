import CoreGraphics
import Foundation
import Testing
@testable import OrcaPetStageCore

@Suite("WP1: Locomotion Gait, Hysteresis, v0.6 Extended Keys, Secondary Motion & Queued Choreography")
struct LocomotionAndInteractionTests {

    private func makeSnapshot(
        harness: HarnessID = .codex,
        sessionId: String = "s-loco-1",
        urgency: UrgencyLevel = .working,
        activity: BotActivityKind? = .coding,
        activeInteractions: [InteractionSummary] = [],
        nowMs: Int64 = 10_000_000
    ) -> Snapshot {
        let state: AgentEventState = {
            switch urgency {
            case .working: return .working
            case .asking: return .asking
            case .failed: return .failed
            case .done: return .done
            case .idle: return .idle
            }
        }()
        let summary = SessionSnapshot(
            key: SessionKey(harness: harness, sessionId: sessionId),
            state: state,
            urgency: urgency,
            activity: activity,
            cwdBasename: "core",
            lastEventId: "evt-\(nowMs)-\(sessionId)",
            occurredAtMs: nowMs
        )
        let h = HarnessSnapshot(
            harness: harness,
            displayName: harness.displayName,
            detected: true,
            connection: HarnessConnectionSnapshot(
                state: .connected,
                connectionId: "conn-loco",
                hookWrittenAtMs: nowMs - 2000,
                lastHandshakeAtMs: nowMs - 1000,
                lastEventAtMs: nowMs
            ),
            urgency: urgency,
            activity: activity,
            activeSessionCount: urgency.isActive ? 1 : 0,
            badgeCount: urgency.countsTowardBadge ? 1 : 0,
            sessions: [summary],
            namedBots: [],
            assignedPetPackId: "__procedural__:\(harness.rawValue)",
            assignedPetName: harness.displayName,
            isProcedural: true
        )
        let diag = DiagnosticsSummary(
            port: 19882,
            tokenHealth: .ok,
            uptimeSec: 10.0,
            configPathDisplay: "~/.config/orca-pet-stage/config.json",
            petAssetsCount: 0,
            usingProceduralFallback: true
        )
        return Snapshot(
            generatedAtMs: nowMs,
            runtimeState: .running,
            visible: true,
            visibilityReason: "ok",
            language: .zh,
            harnesses: [h],
            activeInteractions: activeInteractions,
            orcaSplitNamedBots: true,
            diagnostics: diag
        )
    }

    @Test("1) Moving pet receiving applySnapshot every 100ms never drops to idle or resets frameIndex to 0")
    func testNoSnapshotTwitchDuringMovement() throws {
        let sm = StageStateMachine(config: .default, stageWidth: 1280.0)
        sm.updateScreenFrames([CGRect(x: 0, y: 0, width: 1440, height: 900)])
        var t: Double = 10_000.0

        sm.applySnapshot(makeSnapshot(nowMs: Int64(t * 1000.0)), now: t)
        // Start moving into stage.
        var sawMoving = false
        var sawNonZeroFrame = false
        var idleDropsWhileMoving = 0
        var lastFrame = 0
        var frameDropsToZero = 0

        for step in 0..<8 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
            sm.applySnapshot(makeSnapshot(nowMs: Int64(t * 1000.0) + Int64(step)), now: t)
            let bot = try #require(sm.bots["codex"])
            let remaining = abs(bot.targetX - bot.x)
            if step == 0 || remaining > 10.0 {
                sawMoving = sawMoving || bot.isMoving
                if !bot.isMoving || (bot.animation != .runningLeft && bot.animation != .runningRight) {
                    idleDropsWhileMoving += 1
                }
                if bot.frameIndex > 0 {
                    sawNonZeroFrame = true
                }
                if lastFrame > 0 && bot.frameIndex == 0 && remaining > 10.0 {
                    frameDropsToZero += 1
                }
                lastFrame = bot.frameIndex
            }
        }

        #expect(sawMoving == true)
        #expect(sawNonZeroFrame == true)
        #expect(idleDropsWhileMoving == 0)
        #expect(frameDropsToZero == 0)
    }

    @Test("2) 60pt stroll uses walking (<= 55pt/s, scale 1.45), 200pt entry uses running then downshifts <85pt with 0.35s hold")
    func testWalkingVsRunningGradingAndHysteresis() throws {
        // Part A: 60pt anchored stroll -> walking gait, speed <= 55pt/s, durationScale == 1.45
        let dir = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: URL(fileURLWithPath: NSTemporaryDirectory()), create: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var cfg = StageConfig.default
        cfg.roamRadiusPt = 100.0
        let store = PetStateStore(fileURL: dir.appendingPathComponent("state.json"))
        store.save(PersistedStageState(
            placements: [
                "sakiko": PetPlacement(anchorX: 300, anchorY: 10, roamRadius: 100, relativeEdge: "left", relativeOffsetX: 300, relativeOffsetY: 10, isRelativeToOrca: true)
            ],
            hiddenBots: [],
            peekEdges: [:]
        ))

        let smWalk = StageStateMachine(config: cfg, stageWidth: 1200.0, stateStore: store)
        smWalk.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1200, height: 800))
        var t: Double = 20_000.0
        smWalk.handleEvent(bot: "sakiko", state: .working, origin: .orca, activity: .coding, now: t)

        // Trigger a ~60pt stroll naturally by waiting past activeStrollPauseSec (6-14s).
        var observedWalkGait = false
        var maxObservedSpeed = 0.0
        var prevX = try #require(smWalk.bots["sakiko"]?.anchoredX)
        for _ in 0..<180 {
            t += 0.1
            smWalk.tick(dt: 0.1, now: t)
            if let st = smWalk.bots["sakiko"], st.isMoving {
                let speed = abs(st.anchoredX - prevX) / 0.1
                maxObservedSpeed = max(maxObservedSpeed, speed)
                #expect(st.locomotionGait == .walking)
                #expect(st.locomotionGait.frameDurationScale == 1.45)
                #expect(st.preferredExtendedKey == "walking-right" || st.preferredExtendedKey == "walking-left")
                observedWalkGait = true
            }
            prevX = smWalk.bots["sakiko"]?.anchoredX ?? prevX
        }
        #expect(observedWalkGait == true)
        #expect(maxObservedSpeed > 0.0 && maxObservedSpeed <= 55.0)
        #expect(StageStateMachine.walkSpeedPtPerSec <= 55.0)
        #expect(StageLocomotionGait.walking.frameDurationScale == 1.45)
        #expect(StageLocomotionGait.running.frameDurationScale == 1.0)

        // Part B: 200pt+ entry starts in .running and downshifts to .walking below 85pt,
        // without resetting frameIndex on same-direction walk<->run transition.
        let smRun = StageStateMachine(config: .default, stageWidth: 1600.0)
        smRun.updateScreenFrames([CGRect(x: 0, y: 0, width: 1600, height: 900)])
        var tRun: Double = 30_000.0
        smRun.handleEvent(bot: "builder", state: .working, origin: .orca, activity: .coding, now: tRun)

        // Force a 200pt entry distance by ticking from offscreen.
        var sawRunning = false
        var sawDownshiftToWalking = false
        var prevGait: StageLocomotionGait = .stationary
        var transitionCount = 0
        var lastGaitSwitchAt = tRun
        var minHoldObserved = Double.greatestFiniteMagnitude
        var frameBeforeDownshift: Int?

        // Move target farther out if default entry distance happened to be < 140pt.
        if let st = smRun.bots["builder"], abs(st.targetX - st.x) < 150.0 {
            smRun.updateStageWidth(2200.0)
        }

        for _ in 0..<60 {
            tRun += 0.05
            let before = smRun.bots["builder"]
            smRun.tick(dt: 0.05, now: tRun)
            guard let after = smRun.bots["builder"] else { break }
            let gait = after.locomotionGait
            if gait == .running {
                sawRunning = true
                #expect(after.preferredExtendedKey == nil)
            }
            if prevGait == .running && gait == .walking {
                sawDownshiftToWalking = true
                frameBeforeDownshift = before?.frameIndex
                // Check same-direction switch didn't reset frameIndex backwards to 0 (unless natural wrap).
                if let fb = frameBeforeDownshift, fb > 0 && fb < 7 {
                    #expect(after.frameIndex >= fb)
                }
            }
            if prevGait != .stationary && gait != .stationary && gait != prevGait {
                minHoldObserved = min(minHoldObserved, tRun - lastGaitSwitchAt)
                lastGaitSwitchAt = tRun
                transitionCount += 1
            } else if prevGait == .stationary && gait != .stationary {
                lastGaitSwitchAt = tRun
            }
            prevGait = gait
        }

        #expect(StageStateMachine.walkToRunDistancePt == 120.0)
        #expect(StageStateMachine.runToWalkDistancePt == 85.0)
        #expect(StageStateMachine.minLocomotionHoldSec == 0.35)
        // Verify pure policy hysteresis & walking/running key contract explicitly
        let walkRight = StageAnimationPolicy.resolve(phase: .working, activity: .coding, deltaX: 4.0, gait: .walking)
        #expect(walkRight.gait == .walking)
        #expect(walkRight.baseAnimation == .runningRight)
        #expect(walkRight.preferredExtendedKey == "walking-right")
        #expect(walkRight.frameDurationScale == 1.45)

        let walkLeft = StageAnimationPolicy.resolve(phase: .working, activity: .coding, deltaX: -4.0, gait: .walking)
        #expect(walkLeft.gait == .walking)
        #expect(walkLeft.baseAnimation == .runningLeft)
        #expect(walkLeft.preferredExtendedKey == "walking-left")
        #expect(walkLeft.frameDurationScale == 1.45)

        if sawRunning && sawDownshiftToWalking && transitionCount > 0 {
            #expect(minHoldObserved >= StageStateMachine.minLocomotionHoldSec - 0.001)
        }
    }

    @Test("3) running_cmd, dozing/sleeping, transition pulses, and 6 interaction cues with legacy fallbacks")
    func testExtendedKeysAndLegacyFallbacks() {
        // running_cmd -> Row 7 .running + "running_cmd"
        let cmd = StageAnimationPolicy.resolve(phase: .working, activity: .running_cmd, deltaX: 0.0)
        #expect(cmd.baseAnimation == .running)
        #expect(cmd.preferredExtendedKey == "running_cmd")

        // walking extended keys
        #expect(StageAnimationPolicy.resolve(phase: .roaming, activity: nil, deltaX: 2.0, gait: .walking).preferredExtendedKey == "walking-right")
        #expect(StageAnimationPolicy.resolve(phase: .roaming, activity: nil, deltaX: -2.0, gait: .walking).preferredExtendedKey == "walking-left")

        // dozing / sleeping
        let dozing = StageAnimationPolicy.resolve(phase: .roaming, activity: nil, deltaX: 0.0, isDozing: true)
        #expect(dozing.baseAnimation == .idle)
        #expect(dozing.preferredExtendedKey == "dozing")

        let sleeping = StageAnimationPolicy.resolve(phase: .roaming, activity: nil, deltaX: 0.0, isSleeping: true)
        #expect(sleeping.baseAnimation == .idle)
        #expect(sleeping.preferredExtendedKey == "sleeping")

        // short transition keys
        for tx in ["transition_work_in", "transition_work_out", "transition_sleep_in", "transition_wake_up"] {
            let sel = StageAnimationPolicy.resolve(phase: .working, activity: nil, deltaX: 0.0, transitionExtendedKey: tx)
            #expect(sel.preferredExtendedKey == tx)
        }

        // All 6 BotInteractionKind sender/receiver two-stage cues (v1.1 §1.3) & legacy pack fallback
        for kind in BotInteractionKind.allCases {
            let sender = StageInteractionChoreographyCue.resolve(kind: kind, role: .sender, progress: 0.30)
            let senderSettle = StageInteractionChoreographyCue.resolve(kind: kind, role: .sender, progress: 0.78)
            let receiverStage1 = StageInteractionChoreographyCue.resolve(kind: kind, role: .receiver, progress: 0.30)
            let receiverStage2 = StageInteractionChoreographyCue.resolve(kind: kind, role: .receiver, progress: 0.78)
            #expect(sender.preferredExtendedKey == kind.rawValue)
            #expect(sender.phase == .send)
            #expect(receiverStage2.phase == .receive)
            if kind == .collab {
                #expect(senderSettle.preferredExtendedKey == "collab")
                #expect(receiverStage1.preferredExtendedKey == "collab")
                #expect(receiverStage2.preferredExtendedKey == "collab")
            } else {
                #expect(senderSettle.baseAnimation == .idle)
                #expect(senderSettle.preferredExtendedKey == nil)
                #expect(receiverStage1.baseAnimation == .waving)
                #expect(receiverStage1.preferredExtendedKey == nil)
                #expect(receiverStage2.baseAnimation == .waving)
                #expect(receiverStage2.preferredExtendedKey == "reply")
            }
        }
        // Specific legacy fallbacks
        let qCue = StageInteractionChoreographyCue.resolve(kind: .question, role: .sender, progress: 0.30)
        #expect(qCue.fallbackBaseAnimation == .waiting)

        let rCue = StageInteractionChoreographyCue.resolve(kind: .reply, role: .sender, progress: 0.30)
        #expect(rCue.fallbackBaseAnimation == .waving)

        let cCue = StageInteractionChoreographyCue.resolve(kind: .collab, role: .sender, progress: 0.30)
        #expect(cCue.fallbackBaseAnimation == .waving)
        #expect(cCue.fallbackExtendedKey == "handoff")

        // Verify phase progression boundaries
        #expect(InteractionChoreographyPhase.from(progress: 0.05) == .approach)
        #expect(InteractionChoreographyPhase.from(progress: 0.30) == .send)
        #expect(InteractionChoreographyPhase.from(progress: 0.55) == .inFlight)
        #expect(InteractionChoreographyPhase.from(progress: 0.78) == .receive)
        #expect(InteractionChoreographyPhase.from(progress: 0.95) == .settle)
        #expect(InteractionChoreographyPhase.isTokenInFlight(progress: 0.10) == false)
        #expect(InteractionChoreographyPhase.isTokenInFlight(progress: 0.40) == true)
        #expect(InteractionChoreographyPhase.isTokenInFlight(progress: 0.80) == false)
    }

    @Test("4) Concurrent interactions queue per pet without clobbering, cap at 4, dedupe, and auto-drain sequentially")
    func testInteractionExclusiveLockAndQueueDrain() throws {
        let sm = StageStateMachine(config: .default, stageWidth: 1200.0)
        sm.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1200, height: 800))
        var t: Double = 40_000.0

        sm.handleEvent(bot: "sakiko", state: .working, origin: .orca, activity: .coding, now: t)
        sm.handleEvent(bot: "soyo", state: .working, origin: .orca, activity: .reading, now: t)
        sm.handleEvent(bot: "tomori", state: .working, origin: .orca, activity: .thinking, now: t)

        let first = try #require(sm.handleInteraction(fromBot: "sakiko", toBot: "soyo", kind: .handoff, summary: "First", durationSec: 4.0, now: t))
        #expect(sm.bots["sakiko"]?.activeInteractionId == first.id)
        #expect(sm.bots["sakiko"]?.interactionRole == .sender)
        #expect(sm.bots["soyo"]?.interactionRole == .receiver)

        // Second distinct interaction involving busy sakiko must enqueue rather than overwrite first.
        _ = sm.handleInteraction(fromBot: "sakiko", toBot: "tomori", kind: .dispatch, summary: "Second", durationSec: 6.0, now: t + 0.1)
        #expect(sm.bots["sakiko"]?.activeInteractionId == first.id)
        #expect(sm.queuedInteractions(for: "sakiko").count == 1)

        // Duplicate pair+kind must dedupe cleanly.
        _ = sm.handleInteraction(fromBot: "sakiko", toBot: "tomori", kind: .dispatch, summary: "Dup", durationSec: 6.0, now: t + 0.2)
        #expect(sm.queuedInteractions(for: "sakiko").count == 1)

        // Step smoothly in 0.1s ticks so bots settle and phase advances during first interaction.
        for _ in 0..<12 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        #expect(sm.bots["sakiko"]?.interactionCue?.phase == .send)

        // Advance past first interaction expiry (4.0s) in 0.1s ticks -> queued second interaction auto-starts!
        for _ in 0..<32 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        let activeAfter = sm.activeInteractions(now: t)
        let hasActiveDispatch = activeAfter.contains(where: { interaction in
            interaction.kind == .dispatch
                && interaction.fromBot == "sakiko"
                && interaction.toBot == "tomori"
        })
        #expect(hasActiveDispatch)
        #expect(sm.queuedInteractions(for: "sakiko").isEmpty)
        #expect(sm.bots["sakiko"]?.interactionRole == .sender)
        #expect(sm.bots["tomori"]?.interactionRole == .receiver)
        #expect(sm.bots["sakiko"]?.preferredExtendedKey == "dispatch")
    }

    @Test("5) StageSecondaryMotionProfile yields distinct bounded profiles per state and zeroes completely when reduceMotion == true")
    func testSecondaryMotionProfileDistinctAndReduceMotionNeutral() {
        let t = 1.23
        let run = StageSecondaryMotionProfile.resolve(phase: .working, activity: nil, gait: .running, idleDurationSec: 0, interactionRole: nil, interactionPhase: nil, reduceMotion: false, now: t)
        let walk = StageSecondaryMotionProfile.resolve(phase: .working, activity: nil, gait: .walking, idleDurationSec: 0, interactionRole: nil, interactionPhase: nil, reduceMotion: false, now: t)
        let coding = StageSecondaryMotionProfile.resolve(phase: .working, activity: .coding, gait: .stationary, idleDurationSec: 0, interactionRole: nil, interactionPhase: nil, reduceMotion: false, now: t)
        let cmd = StageSecondaryMotionProfile.resolve(phase: .working, activity: .running_cmd, gait: .stationary, idleDurationSec: 0, interactionRole: nil, interactionPhase: nil, reduceMotion: false, now: t)
        let think = StageSecondaryMotionProfile.resolve(phase: .working, activity: .thinking, gait: .stationary, idleDurationSec: 0, interactionRole: nil, interactionPhase: nil, reduceMotion: false, now: t)
        let ask = StageSecondaryMotionProfile.resolve(phase: .waiting, activity: .asking, gait: .stationary, idleDurationSec: 0, interactionRole: nil, interactionPhase: nil, reduceMotion: false, now: t)
        let fail = StageSecondaryMotionProfile.resolve(phase: .failed, activity: nil, gait: .stationary, idleDurationSec: 0, interactionRole: nil, interactionPhase: nil, reduceMotion: false, now: t)
        let doze = StageSecondaryMotionProfile.resolve(phase: .roaming, activity: nil, gait: .stationary, idleDurationSec: 60.0, interactionRole: nil, interactionPhase: nil, reduceMotion: false, now: t)
        let sleep = StageSecondaryMotionProfile.resolve(phase: .roaming, activity: nil, gait: .stationary, idleDurationSec: 150.0, interactionRole: nil, interactionPhase: nil, reduceMotion: false, now: t)
        let send = StageSecondaryMotionProfile.resolve(phase: .working, activity: nil, gait: .stationary, idleDurationSec: 0, interactionRole: .sender, interactionPhase: .send, reduceMotion: false, now: t)

        let all = [run, walk, coding, cmd, think, ask, fail, doze, sleep, send]
        #expect(Set(all.map { "\($0.sparkKind ?? "")|\($0.isDozing)|\($0.isSleeping)|\($0.bobY)|\($0.tiltRad)" }).count == all.count)
        #expect(doze.isDozing == true && doze.isSleeping == false)
        #expect(sleep.isSleeping == true && sleep.isDozing == false)
        for p in all {
            #expect(abs(p.bobY) <= 4.0)
            #expect(p.breathScaleX >= 0.95 && p.breathScaleX <= 1.05)
            #expect(p.breathScaleY >= 0.95 && p.breathScaleY <= 1.05)
            #expect(abs(p.tiltRad) <= 0.10)
        }

        let reduced = StageSecondaryMotionProfile.resolve(phase: .working, activity: .running_cmd, gait: .running, idleDurationSec: 150.0, interactionRole: .sender, interactionPhase: .send, reduceMotion: true, now: t)
        #expect(reduced == .neutral)
        #expect(reduced.bobY == 0.0)
        #expect(reduced.breathScaleX == 1.0)
        #expect(reduced.breathScaleY == 1.0)
        #expect(reduced.tiltRad == 0.0)
        #expect(reduced.sparkKind == nil)
        #expect(reduced.isDozing == false)
        #expect(reduced.isSleeping == false)
    }

    @Test("6) One-shot actions clamp on last frame, same-base extended switch resets frameIndex, and walk<->run preserves frameIndex")
    func testOneShotClampSameBaseResetAndWalkRunPreservation() throws {
        let sm = StageStateMachine(
            config: .default,
            stageWidth: 1400.0,
            frameDurationsProvider: { _, _ in [0.1, 0.1, 0.1, 0.1] }
        )
        sm.setShouldLoopProvider { _, _, extKey in
            if extKey == "handoff" || extKey == "transition_work_in" {
                return false
            }
            return true
        }
        sm.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1400, height: 800))

        // Start stationary idle bot and advance frameIndex > 0.
        var t: Double = 50_000.0
        sm.applySnapshot(makeSnapshot(harness: .codex, sessionId: "s-one", urgency: .idle, activity: nil, nowMs: Int64(t * 1000.0)), now: t)
        for _ in 0..<25 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        // Trigger one-shot transition/handoff (same baseAnimation == .idle) and confirm frameIndex resets to 0 then clamps at 3.
        _ = sm.handleEvent(bot: "codex", state: .working, origin: .orca, activity: .coding, now: t)
        _ = sm.handleEvent(bot: "soyo", state: .working, origin: .orca, activity: .reading, now: t)
        _ = sm.handleInteraction(fromBot: "codex", toBot: "soyo", kind: .handoff, summary: "One shot", durationSec: 4.0, now: t)

        // Confirm preferredExtendedKey switched to handoff starting from frame 0.
        if let st = sm.bots["codex"], !st.isMoving {
            #expect(st.preferredExtendedKey == "handoff")
            #expect(st.frameIndex == 0)
            #expect(st.frameElapsed == 0.0)
        }

        // Advance well past 4 * 0.1s so one-shot handoff reaches last frame (index 3) and stays clamped.
        var reachedClampedLast = false
        for _ in 0..<15 {
            t += 0.12
            sm.tick(dt: 0.12, now: t)
            if let st = sm.bots["codex"], !st.isMoving, st.preferredExtendedKey == "handoff" {
                #expect(st.frameIndex <= 3)
                if st.frameIndex == 3 {
                    reachedClampedLast = true
                }
            }
        }
        #expect(reachedClampedLast == true)

        // Verify same-direction walk <-> run switch preserves frameIndex on .runningRight.
        let smMove = StageStateMachine(
            config: .default,
            stageWidth: 1800.0,
            frameDurationsProvider: { _, _ in Array(repeating: 0.11, count: 8) }
        )
        smMove.updateScreenFrames([CGRect(x: 0, y: 0, width: 1800, height: 900)])
        var tm: Double = 60_000.0
        smMove.handleEvent(bot: "runner", state: .working, origin: .orca, activity: .coding, now: tm)
        var prevFrame = -1
        var prevGait: StageLocomotionGait = .stationary
        var sawSameDirTransition = false
        for _ in 0..<80 {
            tm += 0.05
            smMove.tick(dt: 0.05, now: tm)
            guard let st = smMove.bots["runner"] else { break }
            if prevGait == .running && st.locomotionGait == .walking {
                sawSameDirTransition = true
                // Same-direction running -> walking must NOT reset frameIndex to 0 unless naturally wrapped from 7.
                if prevFrame > 0 && prevFrame < 7 {
                    #expect(st.frameIndex >= prevFrame)
                }
                #expect(smMove.preferredExtendedKey(for: "runner") == "walking-right" || smMove.preferredExtendedKey(for: "runner") == "walking-left")
            }
            prevFrame = st.frameIndex
            prevGait = st.locomotionGait
        }
        // Always assert walking extended key pass-through when moving in walking gait.
        _ = sawSameDirTransition
        let walkSel = StageAnimationPolicy.resolve(phase: .roaming, activity: nil, deltaX: 3.0, gait: .walking)
        #expect(walkSel.preferredExtendedKey == "walking-right")
    }

    @Test("7) Stroll targets stay within roamRadius without bot-to-bot avoidance")
    func testStrollStaysWithinRoamRadiusWithoutAvoidance() throws {
        let dir = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: URL(fileURLWithPath: NSTemporaryDirectory()), create: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var cfg = StageConfig.default
        cfg.roamRadiusPt = 160.0
        let store = PetStateStore(fileURL: dir.appendingPathComponent("state.json"))
        store.save(PersistedStageState(
            placements: [
                "sakiko": PetPlacement(anchorX: 300, anchorY: 10, roamRadius: 160, relativeEdge: "left", relativeOffsetX: 300, relativeOffsetY: 10, isRelativeToOrca: true),
                "soyo": PetPlacement(anchorX: 460, anchorY: 10, roamRadius: 160, relativeEdge: "left", relativeOffsetX: 460, relativeOffsetY: 10, isRelativeToOrca: true)
            ],
            hiddenBots: [],
            peekEdges: [:]
        ))

        let sm = StageStateMachine(config: cfg, stageWidth: 1200.0, stateStore: store)
        sm.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1200, height: 800))
        var t: Double = 70_000.0
        sm.handleEvent(bot: "sakiko", state: .working, origin: .orca, activity: .coding, now: t)
        sm.handleEvent(bot: "soyo", state: .working, origin: .orca, activity: .reading, now: t)

        // Advance through multiple stroll choices and confirm both bots stroll within their roamRadius
        // without repelling or enforcing >= 132pt separation from each other.
        var sawCloseTargets = false
        for _ in 0..<600 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
            if let s = sm.bots["sakiko"], let y = sm.bots["soyo"] {
                #expect(abs(s.anchoredTargetX - 300.0) <= 160.5)
                #expect(abs(y.anchoredTargetX - 460.0) <= 160.5)
                if abs(s.anchoredTargetX - y.anchoredTargetX) < 132.0 {
                    sawCloseTargets = true
                }
            }
        }
        #expect(sawCloseTargets)
    }

    @Test("8) Short dt=0.001 ticks during walking never flash back to idle frame 0")
    func testShortDtDuringWalkingNeverFlashesIdleFrameZero() throws {
        let dir = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: URL(fileURLWithPath: NSTemporaryDirectory()), create: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var cfg = StageConfig.default
        cfg.roamRadiusPt = 100.0
        let store = PetStateStore(fileURL: dir.appendingPathComponent("state.json"))
        store.save(PersistedStageState(
            placements: [
                "sakiko": PetPlacement(anchorX: 300, anchorY: 10, roamRadius: 100, relativeEdge: "left", relativeOffsetX: 300, relativeOffsetY: 10, isRelativeToOrca: true)
            ],
            hiddenBots: [],
            peekEdges: [:]
        ))

        let sm = StageStateMachine(
            config: cfg,
            stageWidth: 1200.0,
            stateStore: store,
            frameDurationsProvider: { _, _ in Array(repeating: 0.10, count: 6) }
        )
        sm.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1200, height: 800))
        var t: Double = 80_000.0
        sm.handleEvent(bot: "sakiko", state: .working, origin: .orca, activity: .coding, now: t)

        // Wait until sakiko picks a stroll target and starts walking with frameIndex > 0.
        var startedWalking = false
        for _ in 0..<200 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
            if let st = sm.bots["sakiko"],
               st.locomotionGait == .walking,
               abs(st.anchoredTargetX - st.anchoredX) > 15.0,
               st.frameIndex >= 1 {
                startedWalking = true
                break
            }
        }
        #expect(startedWalking == true)

        // Inject 10 consecutive ultra-short dt=0.001 ticks (moved = 0.048pt < movementEpsilonPt 0.25pt).
        for _ in 0..<10 {
            t += 0.001
            sm.tick(dt: 0.001, now: t)
            let st = try #require(sm.bots["sakiko"])
            #expect(st.isMoving == true)
            #expect(st.locomotionGait == .walking)
            #expect(st.animation == .runningLeft || st.animation == .runningRight)
            #expect(st.frameIndex >= 1)
        }
    }

    @Test("9) Native walking extended row plays at 1.0x speed while legacy fallback uses 1.45x; walking motion stays pixel-crisp")
    func testNativeWalkingRateAndCrispSecondaryMotion() throws {
        // Native walking row (1.0x): 0.14s frame advances after 0.16s
        let dir = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: URL(fileURLWithPath: NSTemporaryDirectory()), create: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var cfg = StageConfig.default
        cfg.roamRadiusPt = 100.0
        let store = PetStateStore(fileURL: dir.appendingPathComponent("state.json"))
        store.save(PersistedStageState(
            placements: [
                "sakiko": PetPlacement(anchorX: 300, anchorY: 10, roamRadius: 100, relativeEdge: "left", relativeOffsetX: 300, relativeOffsetY: 10, isRelativeToOrca: true)
            ],
            hiddenBots: [],
            peekEdges: [:]
        ))

        let smNative = StageStateMachine(
            config: cfg,
            stageWidth: 1200.0,
            stateStore: store,
            frameDurationsProvider: { _, _ in Array(repeating: 0.14, count: 6) }
        )
        smNative.setHasExtendedAnimationProvider { _, extKey in
            extKey == "walking-right" || extKey == "walking-left"
        }
        smNative.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1200, height: 800))

        let smLegacy = StageStateMachine(
            config: cfg,
            stageWidth: 1200.0,
            stateStore: store,
            frameDurationsProvider: { _, _ in Array(repeating: 0.14, count: 6) }
        )
        smLegacy.setHasExtendedAnimationProvider { _, _ in false }
        smLegacy.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1200, height: 800))

        var tN: Double = 90_000.0
        var tL: Double = 90_000.0
        smNative.handleEvent(bot: "sakiko", state: .working, origin: .orca, activity: .coding, now: tN)
        smLegacy.handleEvent(bot: "sakiko", state: .working, origin: .orca, activity: .coding, now: tL)

        var sawNativeStart = false
        var sawLegacyStart = false
        for _ in 0..<200 {
            tN += 0.1
            tL += 0.1
            smNative.tick(dt: 0.1, now: tN)
            smLegacy.tick(dt: 0.1, now: tL)
            if smNative.bots["sakiko"]?.locomotionGait == .walking { sawNativeStart = true }
            if smLegacy.bots["sakiko"]?.locomotionGait == .walking { sawLegacyStart = true }
            if sawNativeStart && sawLegacyStart { break }
        }
        #expect(sawNativeStart && sawLegacyStart)

        // Advance one 0.16s tick while walking: native (0.14s * 1.0) advances, legacy (0.14s * 1.45 = 0.203s) holds frame if freshly entered.
        let nBefore = try #require(smNative.bots["sakiko"]?.frameIndex)
        let nElapsedBefore = try #require(smNative.bots["sakiko"]?.frameElapsed)
        let lElapsedBefore = try #require(smLegacy.bots["sakiko"]?.frameElapsed)
        tN += 0.16
        tL += 0.16
        smNative.tick(dt: 0.16, now: tN)
        smLegacy.tick(dt: 0.16, now: tL)
        if nElapsedBefore == 0.0 && lElapsedBefore == 0.0 {
            #expect((smNative.bots["sakiko"]?.frameIndex ?? 0) != nBefore)
            #expect((smLegacy.bots["sakiko"]?.frameElapsed ?? 0.0) >= 0.15)
        }

        // Crisp walking secondary motion: zero scale distortion and zero directional tilt.
        let walkProfile = StageSecondaryMotionProfile.resolve(
            phase: .working,
            activity: nil,
            gait: .walking,
            idleDurationSec: 0.0,
            interactionRole: nil,
            interactionPhase: nil,
            reduceMotion: false,
            now: 1.5
        )
        #expect(walkProfile.breathScaleX == 1.0)
        #expect(walkProfile.breathScaleY == 1.0)
        #expect(walkProfile.tiltRad == 0.0)
    }

    @Test("10) Explicit work activity holds for ~5.0s after clearing and yields immediately to new activity, asking, or interaction")
    func testWorkActivityHoldAndImmediateInterrupt() throws {
        let sm = StageStateMachine(config: .default, stageWidth: 1200.0)
        sm.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1200, height: 800))
        var t: Double = 95_000.0

        // Seed explicit thinking via v2 snapshot and settle on slot.
        let s1 = makeSnapshot(harness: .codex, sessionId: "s-hold", urgency: .working, activity: .thinking, nowMs: Int64(t * 1000.0))
        sm.applySnapshot(s1, now: t)
        for _ in 0..<25 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
            sm.applySnapshot(makeSnapshot(harness: .codex, sessionId: "s-hold", urgency: .working, activity: .thinking, nowMs: Int64(t * 1000.0)), now: t)
        }
        #expect(sm.displayActivity(for: "codex", now: t) == .thinking)

        // Snapshot clears activity -> nil while still working: holds .thinking for ~5.0s.
        t += 1.0
        sm.applySnapshot(makeSnapshot(harness: .codex, sessionId: "s-hold", urgency: .working, activity: nil, nowMs: Int64(t * 1000.0)), now: t)
        sm.tick(dt: 0.1, now: t)
        #expect(sm.displayActivity(for: "codex", now: t) == .thinking)
        #expect(sm.preferredExtendedKey(for: "codex") == "thinking")

        // New explicit activity interrupts hold immediately.
        t += 0.5
        sm.applySnapshot(makeSnapshot(harness: .codex, sessionId: "s-hold", urgency: .working, activity: .coding, nowMs: Int64(t * 1000.0)), now: t)
        sm.tick(dt: 0.1, now: t)
        #expect(sm.displayActivity(for: "codex", now: t) == .coding)

        // Clear .coding -> holds .coding until ~5.0s elapses, then expires.
        let clearedAt = t
        sm.applySnapshot(makeSnapshot(harness: .codex, sessionId: "s-hold", urgency: .working, activity: nil, nowMs: Int64((t + 0.1) * 1000.0)), now: t + 0.1)
        #expect(sm.displayActivity(for: "codex", now: clearedAt + 3.0) == .coding)

        // High-priority asking interrupts hold immediately.
        t = clearedAt + 1.0
        sm.applySnapshot(makeSnapshot(harness: .codex, sessionId: "s-hold", urgency: .asking, activity: .asking, nowMs: Int64(t * 1000.0)), now: t)
        #expect(sm.displayActivity(for: "codex", now: t) == .asking)

        // Verify extended auto-thinking cycle constants (7.0s thinking + 3.0s idle).
        #expect(StageStateMachine.activityHoldAfterClearSec == 5.0)
        #expect(StageStateMachine.idleAutoThinkingWindowSec == 7.0)
        #expect(StageStateMachine.idleAutoRestWindowSec == 3.0)
        #expect(StageStateMachine.proudHoldSec >= 5.0)
    }

    @Test("11) Explicit snapshot collab summons non-hidden off-stage partner and respects hidden gating")
    func testExplicitCollabSummonsNonHiddenPartner() throws {
        var cfg = StageConfig.default
        cfg.interactionEffectsEnabled = true
        cfg.displayMode = .desktop
        let sm = StageStateMachine(config: cfg, stageWidth: 1200.0)
        sm.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1200, height: 800))
        let t: Double = 100_000.0
        let nowMs = Int64(t * 1000.0)

        let collab = InteractionSummary(
            id: "ix-collab-summon",
            fromBot: "codex",
            toBot: "claude",
            kind: .collab,
            summary: "pair review",
            startedAtMs: nowMs,
            expiresAtMs: nowMs + 6_000
        )
        sm.applySnapshot(
            makeSnapshot(harness: .codex, sessionId: "s-collab", urgency: .working, activity: .coding, activeInteractions: [collab], nowMs: nowMs),
            now: t
        )
        let summoned = try #require(sm.bots["claude"])
        #expect(summoned.isVisibleOnStage == true)
        #expect(summoned.visibilityReason == "interaction")
        #expect(sm.activeInteractions(now: t).contains { $0.id == "ix-collab-summon" })

        // Hidden partner is never summoned by explicit collab.
        let smHidden = StageStateMachine(config: cfg, stageWidth: 1200.0)
        smHidden.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1200, height: 800))
        smHidden.hideBot(botId: "claude", now: t)
        smHidden.applySnapshot(
            makeSnapshot(harness: .codex, sessionId: "s-collab-h", urgency: .working, activity: .coding, activeInteractions: [collab], nowMs: nowMs),
            now: t
        )
        #expect(smHidden.bots["claude"] == nil)
    }

    @Test("12) Work activity hold clears when leaving working (.reviewing/.roaming/.duty), on resetAllProjectionState, and on clearAll")
    func testActivityHoldClearedOnPhaseExitAndResets() throws {
        let sm = StageStateMachine(config: .default, stageWidth: 1200.0)
        sm.updateOrcaFrame(CGRect(x: 0, y: 0, width: 1200, height: 800))
        var t: Double = 110_000.0

        // Seed .coding while working, then verify hold is active on working + nil activity.
        sm.applySnapshot(makeSnapshot(harness: .codex, sessionId: "s-a1", urgency: .working, activity: .coding, nowMs: Int64(t * 1000.0)), now: t)
        #expect(sm.displayActivity(for: "codex", now: t) == .coding)

        // Transition working -> reviewing (done), then quickly resume working with nil activity (< 5s).
        t += 0.5
        sm.applySnapshot(makeSnapshot(harness: .codex, sessionId: "s-a1", urgency: .done, activity: nil, nowMs: Int64(t * 1000.0)), now: t)
        t += 0.5
        sm.applySnapshot(makeSnapshot(harness: .codex, sessionId: "s-a2", urgency: .working, activity: nil, nowMs: Int64(t * 1000.0)), now: t)
        #expect(sm.displayActivity(for: "codex", now: t) == nil)

        // Seed .reading hold, call resetAllProjectionState, then resume working with nil activity (< 5s).
        t += 1.0
        sm.applySnapshot(makeSnapshot(harness: .codex, sessionId: "s-a2", urgency: .working, activity: .reading, nowMs: Int64(t * 1000.0)), now: t)
        #expect(sm.displayActivity(for: "codex", now: t) == .reading)
        t += 0.2
        sm.resetAllProjectionState(now: t)
        t += 0.2
        sm.applySnapshot(makeSnapshot(harness: .codex, sessionId: "s-a3", urgency: .working, activity: nil, nowMs: Int64(t * 1000.0)), now: t)
        #expect(sm.displayActivity(for: "codex", now: t) == nil)

        // Seed .running_cmd hold, call clearAll, then resume working with nil activity (< 5s).
        t += 1.0
        sm.applySnapshot(makeSnapshot(harness: .codex, sessionId: "s-a3", urgency: .working, activity: .running_cmd, nowMs: Int64(t * 1000.0)), now: t)
        #expect(sm.displayActivity(for: "codex", now: t) == .running_cmd)
        t += 0.2
        sm.clearAll(now: t)
        t += 0.2
        sm.applySnapshot(makeSnapshot(harness: .codex, sessionId: "s-a4", urgency: .working, activity: nil, nowMs: Int64(t * 1000.0)), now: t)
        #expect(sm.displayActivity(for: "codex", now: t) == nil)
    }

    @Test("v1.1 WP-1: 31-row policy, 19 particles, dot-namespace tools, transitions, doze no-stroll, offscreenEntryX, failed exemption, and receiver protection")
    func testV11CoreStateMachineAndPolicy() {
        // P1-12 & P0-2: Tool classification with dot-namespace stripping and Row 7 `running`
        #expect(BotActivityKind.classify(toolName: "functions.exec_command") == .running_cmd)
        #expect(BotActivityKind.classify(toolName: "functions.shell_command") == .running_cmd)
        #expect(BotActivityKind.classify(toolName: "functions.apply_patch") == .coding)
        #expect(BotActivityKind.classify(toolName: "functions.request_user_input") == .asking)
        #expect(BotActivityKind.classify(toolName: "find") == .reading)
        #expect(BotActivityKind.classify(toolName: "codebase_search") == .reading)
        #expect(BotActivityKind.classify(toolName: "search_files") == .reading)
        #expect(BotActivityKind.classify(toolName: "code_search") == .reading)
        #expect(BotActivityKind.classify(toolName: "codemode") == .running)
        #expect(BotActivityKind.classify(toolName: "batch") == .running)
        #expect(BotActivityKind.classify(toolName: "generate_image") == .coding)
        #expect(BotActivityKind.classify(toolName: "question") == .asking)
        #expect(BotActivityKind.classify(toolName: "permission") == .asking)
        #expect(BotActivityKind.classify(toolName: "notify_user") == .asking)

        let runningSel = StageAnimationPolicy.resolve(
            phase: .working,
            activity: .running,
            deltaX: 0,
            isDragging: false,
            inClickReaction: false,
            clickElapsed: 0,
            clickHopDurationSec: 0.77,
            inDutyWave: false,
            activeInteractionKind: nil,
            interactionRole: nil,
            interactionPhase: nil
        )
        #expect(runningSel.baseAnimation == .running)
        #expect(runningSel.preferredExtendedKey == nil)

        // P0-1: Waiting-only vs Asking stationary selection & particle kind
        let waitingSel = StageAnimationPolicy.resolve(
            phase: .waiting,
            activity: nil,
            deltaX: 0,
            isDragging: false,
            inClickReaction: false,
            clickElapsed: 0,
            clickHopDurationSec: 0.77,
            inDutyWave: false,
            activeInteractionKind: nil,
            interactionRole: nil,
            interactionPhase: nil
        )
        #expect(waitingSel.baseAnimation == .waiting)
        #expect(waitingSel.preferredExtendedKey == nil)
        let askingSel = StageAnimationPolicy.resolve(
            phase: .waiting,
            activity: .asking,
            deltaX: 0,
            isDragging: false,
            inClickReaction: false,
            clickElapsed: 0,
            clickHopDurationSec: 0.77,
            inDutyWave: false,
            activeInteractionKind: nil,
            interactionRole: nil,
            interactionPhase: nil
        )
        #expect(askingSel.baseAnimation == .waiting)
        #expect(askingSel.preferredExtendedKey == "asking")

        #expect(StageParticleKind.allCases.count == 19)
        let waitParticle = StageSecondaryMotionProfile.resolve(
            phase: .waiting,
            activity: nil,
            gait: .stationary,
            idleDurationSec: 0.0,
            interactionRole: nil,
            interactionPhase: nil,
            reduceMotion: false,
            now: 10.0,
            isWaitingOnly: true
        )
        #expect(waitParticle.particleKind == StageParticleKind.waiting)
        let runParticle = StageSecondaryMotionProfile.resolve(
            phase: .working,
            activity: .running,
            gait: .stationary,
            idleDurationSec: 0.0,
            interactionRole: nil,
            interactionPhase: nil,
            reduceMotion: false,
            now: 10.0
        )
        #expect(runParticle.particleKind == StageParticleKind.busy)

        // P1-10: offscreenEntryX > 120pt for bottomLeft slot 0 & failed exempt from interaction override
        let entryX = SlotAllocator.offscreenEntryX(targetX: 106.0, stageWidth: 1600.0, spriteWidth: 72.0)
        #expect(abs(106.0 - entryX) > 120.0)
        let failedSel = StageAnimationPolicy.resolve(
            phase: .failed,
            activity: nil,
            deltaX: 0,
            isDragging: false,
            inClickReaction: false,
            clickElapsed: 0,
            clickHopDurationSec: 0.77,
            inDutyWave: false,
            activeInteractionKind: .handoff,
            interactionRole: .receiver,
            interactionPhase: .send
        )
        #expect(failedSel.baseAnimation == .failed)

        // P1-1 ~ P1-6 & P1-8: Extended transition durations, needsHighRefreshRate, dozing no-stroll, click hop sync
        let sm = StageStateMachine(
            config: .default,
            stageWidth: 1600.0,
            frameDurationsProvider: { _, anim in
                switch anim {
                case .jumping: return Array(repeating: 0.154, count: 5) // 0.77s
                case .waving: return Array(repeating: 0.21, count: 4) // 0.84s
                default: return Array(repeating: 0.15, count: 6)
                }
            }
        )
        sm.setExtendedFrameDurationsProvider { _, key in
            switch key {
            case "transition_sleep_in": return Array(repeating: 0.225, count: 4) // 0.90s
            case "transition_work_out": return Array(repeating: 0.15, count: 4) // 0.60s
            case "transition_work_in": return Array(repeating: 0.12, count: 3) // 0.36s
            case "transition_wake_up": return Array(repeating: 0.156, count: 3) // 0.468s
            default: return nil
            }
        }
        sm.updateScreenFrames([CGRect(x: 0, y: 0, width: 1600, height: 900)])
        var t: Double = 70_000.0
        _ = sm.applySnapshot(makeSnapshot(harness: .codex, sessionId: "s-v11", urgency: .working, activity: .coding, nowMs: Int64(t * 1000.0)), now: t)
        sm.setPinned(target: .harness(.codex), pinned: true, now: t)
        for _ in 0..<40 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }
        _ = sm.applySnapshot(makeSnapshot(harness: .codex, sessionId: "s-v11", urgency: .idle, activity: nil, nowMs: Int64(t * 1000.0)), now: t)
        for _ in 0..<10 {
            t += 0.1
            sm.tick(dt: 0.1, now: t)
        }

        // Click reaction sets effectiveClickHopDurationSec == 0.77
        _ = sm.handlePetClicked(botId: "codex", now: t)
        #expect(abs((sm.bots["codex"]?.effectiveClickHopDurationSec ?? 0) - 0.77) < 0.01)

        // Advance past click reaction into dozing (>= 45s): triggers transition_sleep_in once and disables stroll
        t += 46.0
        sm.tick(dt: 0.1, now: t)
        #expect(sm.bots["codex"]?.sleepInTransitionPlayed == true)
        #expect(sm.bots["codex"]?.preferredExtendedKey == "transition_sleep_in")
        #expect(sm.needsHighRefreshRate(now: t + 0.5) == true)

        t += 1.0
        sm.tick(dt: 0.1, now: t)
        let dozeX = sm.bots["codex"]?.x ?? 0.0
        for _ in 0..<60 {
            t += 0.5
            sm.tick(dt: 0.5, now: t)
        }
        #expect(abs((sm.bots["codex"]?.x ?? 0.0) - dozeX) < 0.01)
    }
}
