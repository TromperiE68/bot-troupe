import Foundation
import Testing
@testable import OrcaPetStageCore

@Suite("TTS Status Poll Offline Backoff Policy Tests")
struct TTSPollBackoffPolicyTests {
    @Test("Healthy idle and active polling intervals remain unchanged")
    func testHealthyIntervals() {
        let policy = TTSPollBackoffPolicy()
        #expect(!policy.isBackingOff)
        #expect(policy.consecutiveFailures == 0)
        #expect(policy.intervalMs(isFastPolling: false) == 850)
        #expect(policy.intervalMs(isFastPolling: true) == 450)
    }

    @Test("Consecutive failures apply stepped backoff 2s -> 5s -> 10s and clamp at cap")
    func testSteppedBackoffAndCap() {
        var policy = TTSPollBackoffPolicy()

        #expect(policy.recordFailure() == 2_000)
        #expect(policy.isBackingOff)
        #expect(policy.consecutiveFailures == 1)
        #expect(policy.intervalMs(isFastPolling: true) == 2_000)

        #expect(policy.recordFailure() == 5_000)
        #expect(policy.consecutiveFailures == 2)
        #expect(policy.intervalMs(isFastPolling: false) == 5_000)

        #expect(policy.recordFailure() == 10_000)
        #expect(policy.consecutiveFailures == 3)
        #expect(policy.intervalMs(isFastPolling: true) == 10_000)

        // Additional failures remain capped at 10s without unbounded counter growth.
        for _ in 0..<10 {
            #expect(policy.recordFailure() == 10_000)
        }
        #expect(policy.consecutiveFailures == TTSPollBackoffPolicy.failureStepsMs.count)
    }

    @Test("Recovery or explicit reset immediately restores normal cadence and restarts backoff on next failure")
    func testRecoveryAndResetCycle() {
        var policy = TTSPollBackoffPolicy()
        _ = policy.recordFailure()
        _ = policy.recordFailure()
        _ = policy.recordFailure()
        #expect(policy.intervalMs(isFastPolling: false) == 10_000)

        policy.reset()
        #expect(!policy.isBackingOff)
        #expect(policy.consecutiveFailures == 0)
        #expect(policy.intervalMs(isFastPolling: false) == 850)
        #expect(policy.intervalMs(isFastPolling: true) == 450)

        // Subsequent failure starts fresh from the first backoff step (2s).
        #expect(policy.recordFailure() == 2_000)
    }

    @Test("Negative initial failure count clamps to zero")
    func testNegativeInitialFailureCountClamps() {
        let policy = TTSPollBackoffPolicy(consecutiveFailures: -5)
        #expect(policy.consecutiveFailures == 0)
        #expect(!policy.isBackingOff)
        #expect(policy.intervalMs(isFastPolling: false) == 850)
    }
}
