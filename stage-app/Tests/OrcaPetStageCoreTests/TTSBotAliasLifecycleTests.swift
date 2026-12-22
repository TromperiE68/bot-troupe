import Foundation
import Testing
@testable import OrcaPetStageCore

@Suite("v0.5.1 TTS Bot Alias Lifecycle Regression Tests")
struct TTSBotAliasLifecycleTests {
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

    private func makeOrcaSnapshot(
        namedBots: [NamedBotSnapshot],
        urgency: UrgencyLevel,
        activity: BotActivityKind?,
        split: Bool = true,
        generatedAtMs: Int64
    ) -> Snapshot {
        let connection = HarnessConnectionSnapshot(
            state: .connected,
            connectionId: "conn-orca",
            hookWrittenAtMs: 1_000,
            lastHandshakeAtMs: 2_000,
            lastEventAtMs: 3_000
        )
        let harness = HarnessSnapshot(
            harness: .orca,
            displayName: "Orca",
            detected: true,
            connection: connection,
            urgency: urgency,
            activity: activity,
            activeSessionCount: urgency.isActive ? 1 : 0,
            badgeCount: urgency.isActive ? 1 : 0,
            sessions: [],
            namedBots: namedBots,
            assignedPetPackId: "__procedural__:orca",
            assignedPetName: "Orca",
            isProcedural: true
        )
        return Snapshot(
            generatedAtMs: generatedAtMs,
            runtimeState: .running,
            visible: true,
            visibilityReason: "ok",
            language: .zh,
            harnesses: [harness],
            orcaSplitNamedBots: split,
            diagnostics: makeDiagnostics()
        )
    }

    private func makeNamedBot(_ slug: String, urgency: UrgencyLevel, activity: BotActivityKind? = nil) -> NamedBotSnapshot {
        NamedBotSnapshot(
            botId: slug,
            displayName: slug.capitalized,
            accentColorHex: "#DF7B95",
            urgency: urgency,
            activity: activity,
            badgeCount: urgency.isActive ? 1 : 0,
            sessions: [],
            assignedPetPackId: "__procedural__:orca:\(slug)",
            assignedPetName: slug.capitalized,
            isProcedural: true
        )
    }

    private func item(
        bot: String,
        text: String,
        source: String,
        groupId: String,
        at: Double,
        audioStartedAt: Double? = nil,
        durationS: Double? = nil
    ) -> TTSRawItem {
        TTSRawItem(
            bot: bot,
            text: text,
            source: source,
            groupId: groupId,
            chunkIndex: 0,
            at: at,
            audioStartedAt: audioStartedAt,
            durationS: durationS
        )
    }

    private func synthesizingPayload(_ item: TTSRawItem) -> TTSStatusPayload {
        TTSStatusPayload(
            status: "ok",
            playing: false,
            synthesizing: true,
            state: "synthesizing",
            current: item,
            recent: []
        )
    }

    private func playingPayload(_ item: TTSRawItem) -> TTSStatusPayload {
        TTSStatusPayload(
            status: "ok",
            playing: true,
            synthesizing: false,
            state: "playing",
            current: item,
            recent: []
        )
    }

    private func stoppedPayload(recent: TTSRawItem) -> TTSStatusPayload {
        TTSStatusPayload(
            status: "ok",
            playing: false,
            synthesizing: false,
            state: "idle",
            current: nil,
            recent: [recent]
        )
    }

    // MARK: - Split named bots (`orca:<slug>`) alias lifecycle

    @Test("Split named bot orca:<slug> keeps its TTS bubble across synthesizing -> playing -> post-play hold for CLI and MCP sources")
    func testSplitNamedBotTTSSurvivesSynthesizingToPlaying() {
        let text = "我是 Sakiko，这是一整句正在播放的语音内容。"
        let cases: [(source: String, rawBot: String)] = [
            ("cli", "sakiko"),
            ("mcp:sakiko", "sakiko")
        ]

        for testCase in cases {
            var cfg = StageConfig.default
            cfg.ttsSpeakEnabled = true
            let sm = StageStateMachine(config: cfg, stageWidth: 1280)

            let t0 = 6_000.0
            let snapshot = makeOrcaSnapshot(
                namedBots: [makeNamedBot("sakiko", urgency: .working, activity: .coding)],
                urgency: .working,
                activity: .coding,
                generatedAtMs: Int64(t0 * 1000.0)
            )
            _ = sm.applySnapshot(snapshot, displayDecision: nil, emitSoundAlerts: false, now: t0)
            var t = t0
            for _ in 0..<50 {
                t += 0.1
                _ = sm.tick(dt: 0.1, now: t)
            }
            #expect(sm.bots["orca:sakiko"]?.phase == .working)
            #expect(sm.bots["sakiko"] == nil)
            #expect(StageStateMachine.ttsBotAliases(for: "orca:sakiko") == ["orca:sakiko", "sakiko"])

            let groupId = "grp-split-\(testCase.source)"
            let tSynth = t + 0.2
            let synthItem = item(
                bot: testCase.rawBot,
                text: text,
                source: testCase.source,
                groupId: groupId,
                at: tSynth
            )
            sm.handleTTSStatus(synthesizingPayload(synthItem), now: tSynth)
            #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)
            #expect(sm.bots["orca:sakiko"]?.bubble?.isFromTTS == true)
            #expect(sm.bots["orca:sakiko"]?.bubble?.wasStreamingTTS == true)
            #expect(sm.bots["orca:sakiko"]?.activeTTSUtterance?.botId == "sakiko")
            #expect(sm.ttsMatcher.isPlaying(botId: "sakiko", now: tSynth))

            // Synthesizing phase: repeated ticks + status polls keep the bubble visible.
            var now = tSynth
            for step in 1...10 {
                now = tSynth + Double(step) * 0.1
                if step % 3 == 0 {
                    sm.handleTTSStatus(synthesizingPayload(synthItem), now: now)
                }
                _ = sm.tick(dt: 0.1, now: now)
                #expect(sm.bots["orca:sakiko"]?.bubble?.text == text, "bubble must stay visible while synthesizing")
            }

            // Real playback begins on the bare slug reported by CLI/MCP.
            let tPlay = now + 0.1
            let playItem = item(
                bot: testCase.rawBot,
                text: text,
                source: testCase.source,
                groupId: groupId,
                at: tSynth,
                audioStartedAt: tPlay
            )
            sm.handleTTSStatus(playingPayload(playItem), now: tPlay)
            #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)
            #expect(sm.bots["orca:sakiko"]?.bubble?.isFromTTS == true)
            #expect(sm.bots["orca:sakiko"]?.bubble?.wasStreamingTTS == true)

            // 6s of playback (well past the old 2.5s wind-down) must never drop or consume the bubble.
            for step in 1...60 {
                now = tPlay + Double(step) * 0.1
                if step % 2 == 0 {
                    sm.handleTTSStatus(playingPayload(playItem), now: now)
                }
                _ = sm.tick(dt: 0.1, now: now)
                #expect(sm.bots["orca:sakiko"]?.bubble?.text == text, "bubble must remain during playback")
                #expect(sm.bots["orca:sakiko"]?.bubble?.wasStreamingTTS == true)
                #expect(sm.ttsMatcher.isPlaying(botId: "sakiko", now: now))
                #expect(sm.ttsMatcher.bestUtterance(for: "sakiko", taskStartedAt: nil, now: now) != nil)
            }

            // Playback ends: utterance is NOT consumed yet, bubble holds for ttsPostPlayHoldSec (4.0s).
            let tEnd = now + 0.1
            let recentItem = item(
                bot: testCase.rawBot,
                text: text,
                source: testCase.source,
                groupId: groupId,
                at: tPlay,
                audioStartedAt: tPlay
            )
            sm.handleTTSStatus(stoppedPayload(recent: recentItem), now: tEnd)
            #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)
            #expect(sm.ttsMatcher.bestUtterance(for: "sakiko", taskStartedAt: nil, now: tEnd) != nil)

            for step in 1...35 {
                let tickTime = tEnd + Double(step) * 0.1
                _ = sm.tick(dt: 0.1, now: tickTime)
                #expect(sm.bots["orca:sakiko"]?.bubble?.text == text, "bubble must hold after playback stops")
            }

            // Past the post-play hold the bubble expires and the utterance is consumed once.
            let afterHold = tEnd + StageStateMachine.ttsPostPlayHoldSec + 0.3
            _ = sm.tick(dt: 0.1, now: afterHold)
            #expect(sm.bots["orca:sakiko"]?.bubble == nil)
            #expect(!sm.ttsMatcher.isPlaying(botId: "sakiko", now: afterHold))
            #expect(sm.ttsMatcher.bestUtterance(for: "sakiko", taskStartedAt: nil, now: afterHold) == nil)
        }
    }

    // MARK: - On-demand summon path in split named bots mode

    @Test("Absent split named bot summoned by bare-slug synthesizing TTS shows its text and holds through playback")
    func testSplitNamedBotSummonedBySlugTTSUsesAlias() {
        let text = "Sakiko 主动播报一条需要完整显示的语音。"
        var cfg = StageConfig.default
        cfg.ttsSpeakEnabled = true
        let sm = StageStateMachine(config: cfg, stageWidth: 1280)

        let t0 = 9_000.0
        let idleSnapshot = makeOrcaSnapshot(
            namedBots: [],
            urgency: .idle,
            activity: nil,
            generatedAtMs: Int64(t0 * 1000.0)
        )
        _ = sm.applySnapshot(idleSnapshot, displayDecision: nil, emitSoundAlerts: false, now: t0)
        #expect(sm.bots["orca:sakiko"] == nil)

        let groupId = "grp-summon-mcp"
        let tSynth = t0 + 0.5
        let synthItem = item(
            bot: "sakiko",
            text: text,
            source: "mcp:sakiko",
            groupId: groupId,
            at: tSynth,
            durationS: 20.0
        )
        sm.handleTTSStatus(synthesizingPayload(synthItem), now: tSynth)
        #expect(sm.bots["orca:sakiko"] != nil)
        #expect(sm.bots["sakiko"] == nil)

        // Let the summoned pet walk in; applySteadyPhase(.reviewing) must resolve the slug alias
        // and render the TTS text (not a generic done fallback bubble).
        var now = tSynth
        for step in 1...70 {
            now = tSynth + Double(step) * 0.1
            if step % 5 == 0 {
                sm.handleTTSStatus(synthesizingPayload(synthItem), now: now)
            }
            _ = sm.tick(dt: 0.1, now: now)
        }
        #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)
        #expect(sm.bots["orca:sakiko"]?.bubble?.kind == .tts)
        #expect(sm.bots["orca:sakiko"]?.bubble?.isFromTTS == true)
        #expect(sm.bots["orca:sakiko"]?.activeTTSUtterance?.botId == "sakiko")

        // Playback starts.
        let tPlay = now + 0.1
        let playItem = item(
            bot: "sakiko",
            text: text,
            source: "mcp:sakiko",
            groupId: groupId,
            at: tSynth,
            audioStartedAt: tPlay,
            durationS: 20.0
        )
        sm.handleTTSStatus(playingPayload(playItem), now: tPlay)
        for step in 1...30 {
            now = tPlay + Double(step) * 0.1
            if step % 2 == 0 {
                sm.handleTTSStatus(playingPayload(playItem), now: now)
            }
            _ = sm.tick(dt: 0.1, now: now)
            #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)
        }

        // Playback stops -> hold 4.0s, then expire + consume.
        let tEnd = now + 0.1
        let recentItem = item(
            bot: "sakiko",
            text: text,
            source: "mcp:sakiko",
            groupId: groupId,
            at: tPlay,
            audioStartedAt: tPlay,
            durationS: 20.0
        )
        sm.handleTTSStatus(stoppedPayload(recent: recentItem), now: tEnd)
        for step in 1...35 {
            _ = sm.tick(dt: 0.1, now: tEnd + Double(step) * 0.1)
            #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)
        }
        let afterHold = tEnd + StageStateMachine.ttsPostPlayHoldSec + 0.3
        _ = sm.tick(dt: 0.1, now: afterHold)
        #expect(sm.bots["orca:sakiko"]?.bubble == nil)
        #expect(sm.ttsMatcher.bestUtterance(for: "sakiko", taskStartedAt: nil, now: afterHold) == nil)
    }

    // MARK: - Legacy flat slug entity id

    @Test("Legacy flat slug entity id still shows and holds TTS bubbles for CLI and MCP sources")
    func testLegacyFlatSlugEntityTTSLifecycle() {
        let text = "旧版平铺实体的语音气泡保持正常。"
        let cases: [(source: String, rawBot: String)] = [
            ("cli", "sakiko"),
            ("mcp:sakiko", "sakiko")
        ]

        for testCase in cases {
            var cfg = StageConfig.default
            cfg.ttsSpeakEnabled = true
            let sm = StageStateMachine(config: cfg, stageWidth: 1280)

            let t0 = 12_000.0
            sm.handleAgentStatus(bot: "sakiko", state: .working, now: t0)
            var t = t0
            for _ in 0..<50 {
                t += 0.1
                _ = sm.tick(dt: 0.1, now: t)
            }
            #expect(sm.bots["sakiko"]?.phase == .working)
            #expect(sm.bots["orca:sakiko"] == nil)

            let groupId = "grp-legacy-\(testCase.source)"
            let tSynth = t + 0.2
            let synthItem = item(
                bot: testCase.rawBot,
                text: text,
                source: testCase.source,
                groupId: groupId,
                at: tSynth
            )
            sm.handleTTSStatus(synthesizingPayload(synthItem), now: tSynth)
            #expect(sm.bots["sakiko"]?.bubble?.text == text)
            #expect(sm.bots["sakiko"]?.bubble?.isFromTTS == true)

            var now = tSynth
            for step in 1...10 {
                now = tSynth + Double(step) * 0.1
                if step % 3 == 0 {
                    sm.handleTTSStatus(synthesizingPayload(synthItem), now: now)
                }
                _ = sm.tick(dt: 0.1, now: now)
                #expect(sm.bots["sakiko"]?.bubble?.text == text)
            }

            let tPlay = now + 0.1
            let playItem = item(
                bot: testCase.rawBot,
                text: text,
                source: testCase.source,
                groupId: groupId,
                at: tSynth,
                audioStartedAt: tPlay
            )
            sm.handleTTSStatus(playingPayload(playItem), now: tPlay)
            for step in 1...50 {
                now = tPlay + Double(step) * 0.1
                if step % 2 == 0 {
                    sm.handleTTSStatus(playingPayload(playItem), now: now)
                }
                _ = sm.tick(dt: 0.1, now: now)
                #expect(sm.bots["sakiko"]?.bubble?.text == text)
                #expect(sm.ttsMatcher.isPlaying(botId: "sakiko", now: now))
            }

            let tEnd = now + 0.1
            let recentItem = item(
                bot: testCase.rawBot,
                text: text,
                source: testCase.source,
                groupId: groupId,
                at: tPlay,
                audioStartedAt: tPlay
            )
            sm.handleTTSStatus(stoppedPayload(recent: recentItem), now: tEnd)
            for step in 1...35 {
                _ = sm.tick(dt: 0.1, now: tEnd + Double(step) * 0.1)
                #expect(sm.bots["sakiko"]?.bubble?.text == text)
            }
            let afterHold = tEnd + StageStateMachine.ttsPostPlayHoldSec + 0.3
            _ = sm.tick(dt: 0.1, now: afterHold)
            #expect(sm.bots["sakiko"]?.bubble == nil)
            #expect(sm.ttsMatcher.bestUtterance(for: "sakiko", taskStartedAt: nil, now: afterHold) == nil)
        }
    }

    // MARK: - Asking protection alias lookup

    @Test("Split named bot asking protection recognizes slug TTS playback through aliases")
    func testSplitNamedBotAskingSuppressionUsesAlias() {
        var cfg = StageConfig.default
        cfg.ttsSpeakEnabled = true
        let sm = StageStateMachine(config: cfg, stageWidth: 1280)

        let t0 = 15_000.0
        let askSnapshot = makeOrcaSnapshot(
            namedBots: [makeNamedBot("sakiko", urgency: .asking, activity: .asking)],
            urgency: .asking,
            activity: .asking,
            generatedAtMs: Int64(t0 * 1000.0)
        )
        _ = sm.applySnapshot(askSnapshot, displayDecision: nil, emitSoundAlerts: false, now: t0)
        #expect(sm.bots["orca:sakiko"]?.bubble?.kind == .asking)

        let t = t0 + 1.0
        let playItem = item(
            bot: "sakiko",
            text: "正在说明情况",
            source: "cli",
            groupId: "grp-ask",
            at: t
        )
        sm.handleTTSStatus(playingPayload(playItem), now: t)
        #expect(sm.bots["orca:sakiko"]?.bubble?.kind == .asking)

        // Re-projecting the asking snapshot must recognize the slug playback via alias.
        _ = sm.applySnapshot(askSnapshot, displayDecision: nil, emitSoundAlerts: false, now: t + 0.2)
        #expect(sm.bots["orca:sakiko"]?.bubble?.kind == .asking)
        #expect(sm.bots["orca:sakiko"]?.speechSuppressedByAsking == true)

        // Alias helper sanity across namespaces.
        #expect(StageStateMachine.ttsBotAliases(for: "orca:sakiko") == ["orca:sakiko", "sakiko"])
        #expect(StageStateMachine.ttsBotAliases(for: "sakiko") == ["sakiko", "orca:sakiko"])
        #expect(StageStateMachine.ttsBotAliases(for: "claude-code") == ["claude-code"])
    }

    // MARK: - Anchored hard-TTL refresh across synthesizing -> playing

    @Test("Long 9.24s playback after 3s synthesis keeps full 4.0s post-play hold beyond the synth-anchored 14s cap")
    func testLongPlaybackKeepsFullPostPlayHoldAfterSynthAnchor() {
        let text = "这是一句九秒多的长语音，播完后仍应完整驻留四秒。"
        let cases: [(source: String, rawBot: String)] = [
            ("cli", "sakiko"),
            ("mcp:sakiko", "sakiko")
        ]

        for testCase in cases {
            var cfg = StageConfig.default
            cfg.ttsSpeakEnabled = true
            let sm = StageStateMachine(config: cfg, stageWidth: 1280)

            let t0 = 20_000.0
            let snapshot = makeOrcaSnapshot(
                namedBots: [makeNamedBot("sakiko", urgency: .working, activity: .coding)],
                urgency: .working,
                activity: .coding,
                generatedAtMs: Int64(t0 * 1000.0)
            )
            _ = sm.applySnapshot(snapshot, displayDecision: nil, emitSoundAlerts: false, now: t0)
            var now = t0
            for _ in 0..<50 {
                now += 0.1
                _ = sm.tick(dt: 0.1, now: now)
            }
            #expect(sm.bots["orca:sakiko"]?.phase == .working)

            let groupId = "grp-long-hold-\(testCase.source)"
            let tSynth = now + 0.2
            let synthItem = item(
                bot: testCase.rawBot,
                text: text,
                source: testCase.source,
                groupId: groupId,
                at: tSynth
            )
            sm.handleTTSStatus(synthesizingPayload(synthItem), now: tSynth)
            #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)

            // 3s synthesizing phase: bubble created with the synth-era hard cap.
            now = tSynth
            for step in 1...30 {
                now = tSynth + Double(step) * 0.1
                if step % 3 == 0 {
                    sm.handleTTSStatus(synthesizingPayload(synthItem), now: now)
                }
                _ = sm.tick(dt: 0.1, now: now)
                #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)
            }

            // Playback starts and runs 9.24s.
            let tPlay = now + 0.1
            let playItem = item(
                bot: testCase.rawBot,
                text: text,
                source: testCase.source,
                groupId: groupId,
                at: tSynth,
                audioStartedAt: tPlay,
                durationS: 9.24
            )
            sm.handleTTSStatus(playingPayload(playItem), now: tPlay)
            #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)
            #expect(sm.bots["orca:sakiko"]?.bubble?.hardExpiresAt ?? 0 >= tPlay + 14.0 - 0.001)

            for step in 1...92 {
                now = tPlay + Double(step) * 0.1
                if step % 2 == 0 {
                    sm.handleTTSStatus(playingPayload(playItem), now: now)
                }
                _ = sm.tick(dt: 0.1, now: now)
                #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)
            }
            now = tPlay + 9.24
            sm.handleTTSStatus(playingPayload(playItem), now: now)
            _ = sm.tick(dt: 0.04, now: now)
            #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)

            // Stop: full 4.0s hold is honored even though total runtime now exceeds 14s.
            let tStop = now
            let recentItem = item(
                bot: testCase.rawBot,
                text: text,
                source: testCase.source,
                groupId: groupId,
                at: tPlay,
                audioStartedAt: tPlay,
                durationS: 9.24
            )
            sm.handleTTSStatus(stoppedPayload(recent: recentItem), now: tStop)
            #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)

            for step in 1...39 {
                _ = sm.tick(dt: 0.1, now: tStop + Double(step) * 0.1)
                #expect(sm.bots["orca:sakiko"]?.bubble?.text == text, "bubble must stay for the full post-play hold")
            }
            #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)
            #expect(sm.ttsMatcher.bestUtterance(for: "sakiko", taskStartedAt: nil, now: tStop + 3.9) != nil)

            let afterHold = tStop + 4.3
            _ = sm.tick(dt: 0.4, now: afterHold)
            #expect(sm.bots["orca:sakiko"]?.bubble == nil)
            #expect(!sm.ttsMatcher.isPlaying(botId: "sakiko", now: afterHold))
            #expect(sm.ttsMatcher.bestUtterance(for: "sakiko", taskStartedAt: nil, now: afterHold) == nil)
        }
    }

    @Test("Duration 16s with 6s synthesis re-anchors to the 20s hard TTL and never expires before playback ends")
    func testLongDurationTTSPreventsEarlyExpiryBeforePlaybackEnds() {
        let text = "这是一句十六秒的语音，播放结束前气泡都不能提前过期。"
        let cases: [(source: String, rawBot: String)] = [
            ("cli", "sakiko"),
            ("mcp:sakiko", "sakiko")
        ]

        for testCase in cases {
            var cfg = StageConfig.default
            cfg.ttsSpeakEnabled = true
            let sm = StageStateMachine(config: cfg, stageWidth: 1280)

            let t0 = 24_000.0
            let snapshot = makeOrcaSnapshot(
                namedBots: [makeNamedBot("sakiko", urgency: .working, activity: .coding)],
                urgency: .working,
                activity: .coding,
                generatedAtMs: Int64(t0 * 1000.0)
            )
            _ = sm.applySnapshot(snapshot, displayDecision: nil, emitSoundAlerts: false, now: t0)
            var now = t0
            for _ in 0..<50 {
                now += 0.1
                _ = sm.tick(dt: 0.1, now: now)
            }

            let groupId = "grp-long-duration-\(testCase.source)"
            let tSynth = now + 0.2
            let synthItem = item(
                bot: testCase.rawBot,
                text: text,
                source: testCase.source,
                groupId: groupId,
                at: tSynth,
                durationS: 16.0
            )
            sm.handleTTSStatus(synthesizingPayload(synthItem), now: tSynth)
            #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)

            // 6s synthesizing phase.
            now = tSynth
            for step in 1...60 {
                now = tSynth + Double(step) * 0.1
                if step % 5 == 0 {
                    sm.handleTTSStatus(synthesizingPayload(synthItem), now: now)
                }
                _ = sm.tick(dt: 0.1, now: now)
                #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)
            }

            // Playback starts; anchored hard TTL is 16 + 4 = 20s from audio start.
            let tPlay = now + 0.1
            let playItem = item(
                bot: testCase.rawBot,
                text: text,
                source: testCase.source,
                groupId: groupId,
                at: tSynth,
                audioStartedAt: tPlay,
                durationS: 16.0
            )
            sm.handleTTSStatus(playingPayload(playItem), now: tPlay)
            #expect(sm.bots["orca:sakiko"]?.bubble?.hardExpiresAt ?? 0 >= tPlay + 20.0 - 0.001)

            for step in 1...160 {
                now = tPlay + Double(step) * 0.1
                if step % 4 == 0 {
                    sm.handleTTSStatus(playingPayload(playItem), now: now)
                }
                _ = sm.tick(dt: 0.1, now: now)
                #expect(sm.bots["orca:sakiko"]?.bubble?.text == text, "bubble must never expire during playback")
                #expect(sm.ttsMatcher.isPlaying(botId: "sakiko", now: now))
            }
            #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)

            // Stop at tPlay + 16s -> full 4s hold until tPlay + 20s.
            let tStop = now
            let recentItem = item(
                bot: testCase.rawBot,
                text: text,
                source: testCase.source,
                groupId: groupId,
                at: tPlay,
                audioStartedAt: tPlay,
                durationS: 16.0
            )
            sm.handleTTSStatus(stoppedPayload(recent: recentItem), now: tStop)
            for step in 1...39 {
                _ = sm.tick(dt: 0.1, now: tStop + Double(step) * 0.1)
                #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)
            }
            let afterHold = tStop + 4.3
            _ = sm.tick(dt: 0.4, now: afterHold)
            #expect(sm.bots["orca:sakiko"]?.bubble == nil)
            #expect(sm.ttsMatcher.bestUtterance(for: "sakiko", taskStartedAt: nil, now: afterHold) == nil)
        }
    }

    @Test("Reviewing-phase TTS bubble with an older phaseEnteredAt keeps anchored deadline through long playback")
    func testReviewingPhaseBubbleUsesAnchoredDeadlineBeyondOldPhaseCap() {
        let text = "完成后的长语音气泡也不能被旧阶段时间截断。"
        var cfg = StageConfig.default
        cfg.ttsSpeakEnabled = true
        let sm = StageStateMachine(config: cfg, stageWidth: 1280)

        let t0 = 28_000.0
        let snapshot = makeOrcaSnapshot(
            namedBots: [makeNamedBot("sakiko", urgency: .done, activity: nil)],
            urgency: .done,
            activity: nil,
            generatedAtMs: Int64(t0 * 1000.0)
        )
        _ = sm.applySnapshot(snapshot, displayDecision: nil, emitSoundAlerts: false, now: t0)
        var now = t0
        for _ in 0..<60 {
            now += 0.1
            _ = sm.tick(dt: 0.1, now: now)
            if sm.bots["orca:sakiko"]?.phase == .reviewing { break }
        }
        #expect(sm.bots["orca:sakiko"]?.phase == .reviewing)
        let phaseEnteredAt = sm.bots["orca:sakiko"]?.phaseEnteredAt ?? now

        // 1.5s later (still within reviewing), a 3s-synth + 9.24s-play utterance starts.
        for _ in 0..<15 {
            now += 0.1
            _ = sm.tick(dt: 0.1, now: now)
        }
        let tSynth = now + 0.2
        #expect(tSynth > phaseEnteredAt)
        let groupId = "grp-review-anchor"
        let synthItem = item(
            bot: "sakiko",
            text: text,
            source: "mcp:sakiko",
            groupId: groupId,
            at: tSynth
        )
        sm.handleTTSStatus(synthesizingPayload(synthItem), now: tSynth)
        #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)
        #expect(sm.bots["orca:sakiko"]?.bubble?.hardExpiresAt ?? 0 >= tSynth + 14.0 - 0.001)

        now = tSynth
        for step in 1...30 {
            now = tSynth + Double(step) * 0.1
            if step % 3 == 0 {
                sm.handleTTSStatus(synthesizingPayload(synthItem), now: now)
            }
            _ = sm.tick(dt: 0.1, now: now)
            #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)
        }

        let tPlay = now + 0.1
        let playItem = item(
            bot: "sakiko",
            text: text,
            source: "mcp:sakiko",
            groupId: groupId,
            at: tSynth,
            audioStartedAt: tPlay,
            durationS: 9.24
        )
        sm.handleTTSStatus(playingPayload(playItem), now: tPlay)
        #expect(sm.bots["orca:sakiko"]?.bubble?.hardExpiresAt ?? 0 >= tPlay + 14.0 - 0.001)
        for step in 1...92 {
            now = tPlay + Double(step) * 0.1
            if step % 2 == 0 {
                sm.handleTTSStatus(playingPayload(playItem), now: now)
            }
            _ = sm.tick(dt: 0.1, now: now)
            #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)
        }
        now = tPlay + 9.24
        sm.handleTTSStatus(playingPayload(playItem), now: now)
        _ = sm.tick(dt: 0.04, now: now)
        #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)

        let tStop = now
        let recentItem = item(
            bot: "sakiko",
            text: text,
            source: "mcp:sakiko",
            groupId: groupId,
            at: tPlay,
            audioStartedAt: tPlay,
            durationS: 9.24
        )
        sm.handleTTSStatus(stoppedPayload(recent: recentItem), now: tStop)
        for step in 1...39 {
            _ = sm.tick(dt: 0.1, now: tStop + Double(step) * 0.1)
            #expect(sm.bots["orca:sakiko"]?.bubble?.text == text)
        }
        let afterHold = tStop + 4.3
        _ = sm.tick(dt: 0.4, now: afterHold)
        #expect(sm.bots["orca:sakiko"]?.bubble == nil)
        #expect(sm.ttsMatcher.bestUtterance(for: "sakiko", taskStartedAt: nil, now: afterHold) == nil)
    }
}
