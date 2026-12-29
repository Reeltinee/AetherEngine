import Testing
@testable import AetherEngine

/// A live producer keeps writing segments when its sound has left the picture, so nothing else notices.
@Suite("Live A/V watchdog")
struct LiveAVWatchdogTests {
    /// Writes `seconds` of picture at 30 fps, with sound every 32 ms at `offset` seconds from it unless
    /// `sound` says otherwise for that picture time. Returns the first verdict.
    private func run(_ dog: inout LiveAVWatchdog, from start: Double = 0, seconds: Double,
                     offset: Double = 0.02, copyShift: Double? = nil,
                     sound: (Double) -> Bool = { _ in true }) -> LiveAVWatchdog.Verdict? {
        var v = start, nextAudio = start
        while v < start + seconds {
            while nextAudio <= v {
                if sound(nextAudio) { dog.noteAudio(outputSeconds: nextAudio + offset, copyShift: copyShift) }
                nextAudio += 0.032
            }
            if let verdict = dog.noteVideo(outputSeconds: v) { return verdict }
            v += 1.0 / 30
        }
        return nil
    }

    @Test("sound in step, or within a source's interleave, never trips it")
    func inStep() {
        var dog = LiveAVWatchdog()
        #expect(run(&dog, seconds: 60) == nil)
        var late = LiveAVWatchdog()
        #expect(run(&late, seconds: 60, offset: 0.9) == nil)
    }

    @Test("a quiet opening snapped to a seam is recovered even below the interleave limit")
    func shiftedCopy() {
        for delta in [-1.270, -0.5, 0.5, 1.270] {
            var dog = LiveAVWatchdog()
            #expect(run(&dog, seconds: 5, offset: delta, copyShift: delta) == nil)
            guard case .outOfStep(let error)? = run(&dog, from: 5, seconds: 3, offset: delta, copyShift: delta) else {
                Issue.record("missed a persistent copy clock error")
                continue
            }
            #expect(abs(error - delta) < 0.04)
        }
    }

    @Test("interleave, different source clocks, brief shifts and silence do not qualify")
    func shiftedCopyControls() {
        var dog = LiveAVWatchdog()
        #expect(run(&dog, seconds: 10, offset: -1.27, copyShift: 0) == nil)
        #expect(run(&dog, from: 10, seconds: 10, offset: 0.02, copyShift: -1.27) == nil)
        #expect(run(&dog, from: 20, seconds: 5, offset: -1.27, copyShift: -1.27) == nil)
        dog.reset()
        #expect(run(&dog, from: 25, seconds: 5, offset: -1.27, copyShift: -1.27) == nil)
        #expect(run(&dog, from: 30, seconds: 2, sound: { _ in false }) == nil)
        #expect(run(&dog, from: 32, seconds: 5, offset: -1.27, copyShift: -1.27) == nil)
        #expect(run(&dog, from: 37, seconds: 10, offset: 0.02, copyShift: 0) == nil)
    }

    @Test("sound written 2 s off the picture trips it after the hold, not before")
    func outOfStep() {
        var dog = LiveAVWatchdog()
        #expect(run(&dog, seconds: LiveAVWatchdog.divergenceHoldSeconds - 0.5, offset: 2) == nil)
        var held = LiveAVWatchdog()
        guard case .outOfStep(let s)? = run(&held, seconds: 30, offset: 2) else {
            Issue.record("no out-of-step verdict")
            return
        }
        #expect(abs(s - 2) < 0.1)
    }

    @Test("an outage shorter than the starvation limit is no verdict, and resets the hold")
    func shortOutage() {
        var dog = LiveAVWatchdog()
        // The sound stops 2 s before a seam (the antenna outage shape).
        #expect(run(&dog, seconds: 30, sound: { !(12...14).contains($0) }) == nil)
    }

    @Test("sound that stops for good is starved after the limit")
    func starved() {
        var dog = LiveAVWatchdog()
        guard case .starved(let s)? = run(&dog, seconds: 40, sound: { $0 < 10 }) else {
            Issue.record("no starved verdict")
            return
        }
        #expect(s >= LiveAVWatchdog.starvationSeconds && s < LiveAVWatchdog.starvationSeconds + 0.1)
    }

    @Test("a seam resets the measure, and sound that never returns after it still counts as starved")
    func seam() {
        var dog = LiveAVWatchdog()
        #expect(run(&dog, seconds: 10) == nil)
        dog.reset()
        // Picture continues on the rebased timeline; no sound comes back.
        guard case .starved? = run(&dog, from: 500, seconds: 20, sound: { _ in false }) else {
            Issue.record("no starved verdict after the seam")
            return
        }
    }

    @Test("no sound from the start is not starvation (a silent channel is the route's business)")
    func neverHadSound() {
        var dog = LiveAVWatchdog()
        #expect(run(&dog, seconds: 30, sound: { _ in false }) == nil)
    }

    @Test("starvation the producer accepted (it plays on over silence) is no verdict until sound returns")
    func acceptedStarvation() {
        var dog = LiveAVWatchdog()
        guard case .starved? = run(&dog, seconds: 20, sound: { $0 < 5 }) else {
            Issue.record("no starved verdict")
            return
        }
        dog.acceptStarvation()
        #expect(run(&dog, from: 20, seconds: 20, sound: { _ in false }) == nil)
        // Sound back, then gone again: starved once more.
        guard case .starved? = run(&dog, from: 40, seconds: 20, sound: { $0 < 42 }) else {
            Issue.record("no starved verdict after the sound came back and left")
            return
        }
    }

    @Test("sound the producer cannot follow withdraws an accepted starvation")
    func withdrawnAcceptance() {
        var dog = LiveAVWatchdog()
        guard case .starved? = run(&dog, seconds: 20, sound: { $0 < 5 }) else {
            Issue.record("no starved verdict")
            return
        }
        dog.acceptStarvation()
        #expect(run(&dog, from: 20, seconds: 5, sound: { _ in false }) == nil)
        dog.withdrawStarvationAcceptance()
        guard case .starved? = run(&dog, from: 25, seconds: 2, sound: { _ in false }) else {
            Issue.record("still no verdict after the acceptance was withdrawn")
            return
        }
    }
}
