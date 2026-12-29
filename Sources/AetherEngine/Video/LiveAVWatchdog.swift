import Foundation

/// Watches a live producer's written output for sound that has left the picture, which no other
/// recovery notices: the pump keeps writing, the segments keep coming, and AVPlayer plays them. Fed the
/// output time (seconds, on the session's media timeline) of every audio and video packet written.
///
/// Two verdicts, both measured in seconds of written picture so a stalled source can never trip them:
/// - **Out of step:** sound is still being written, but more than `divergenceSeconds` away from the
///   picture, for `divergenceHoldSeconds` on end. A seam that rebased the two streams apart is the usual
///   cause. A source's own interleave stays well inside the limit, and a sound outage is not counted
///   (no sound is being written during it). A smaller shift can also qualify when
///   the input timestamps agree and the producer moved the tracks apart.
/// - **Starved:** sound had been written, and then none for `starvationSeconds` of picture. The
///   audio-follow and codec-change paths act within a second or two, so this is a source whose sound
///   went where the producer cannot follow it.
///
/// `reset()` at every seam, where the two streams legitimately jump at different reads.
struct LiveAVWatchdog: Sendable, Equatable {
    static let divergenceSeconds = 1.5
    static let divergenceHoldSeconds = 6.0
    static let starvationSeconds = 8.0
    /// Sound written within this much picture counts as flowing.
    static let flowingWindowSeconds = 1.0

    enum Verdict: Sendable, Equatable, CustomStringConvertible {
        /// Sound minus picture, seconds.
        case outOfStep(seconds: Double)
        /// Seconds of picture written since the last sound.
        case starved(seconds: Double)

        var description: String {
            switch self {
            case .outOfStep(let s): return String(format: "sound %+.2fs from the picture", s)
            case .starved(let s): return String(format: "no sound for %.1fs of picture", s)
            }
        }
    }

    private var lastAudioEnd: Double?
    /// Sound was written at some point this producer: starvation counts only after that.
    private var hadSound = false
    /// Picture time when sound was last written.
    private var audioWrittenAtVideo: Double?
    private var lastVideo: Double?
    private var outOfStepSince: Double?
    /// How far the producer moved the sound relative to the picture. Only
    /// available for copied audio from the same input as the picture.
    private var copyShift: Double?
    private var shiftedSince: Double?
    /// The producer keeps the picture playing over the silence (its silence keeper), so starvation is no
    /// verdict until sound has been written again.
    private var starvationAccepted = false

    mutating func noteAudio(outputSeconds: Double, copyShift: Double? = nil) {
        guard outputSeconds.isFinite else { return }
        self.copyShift = copyShift
        lastAudioEnd = outputSeconds
        hadSound = true
        starvationAccepted = false
        audioWrittenAtVideo = lastVideo ?? audioWrittenAtVideo
    }

    /// Feeds one written picture time. Returns a verdict once one holds.
    mutating func noteVideo(outputSeconds video: Double) -> Verdict? {
        guard video.isFinite else { return nil }
        lastVideo = video
        guard hadSound else { return nil }
        // After a seam the silence counts from the first picture on the new timeline.
        let writtenAt = audioWrittenAtVideo ?? video
        if audioWrittenAtVideo == nil { audioWrittenAtVideo = video }
        let silentFor = video - writtenAt
        if silentFor >= Self.starvationSeconds { return starvationAccepted ? nil : .starved(seconds: silentFor) }
        guard let audio = lastAudioEnd else { return nil }
        guard silentFor < Self.flowingWindowSeconds else {
            outOfStepSince = nil
            shiftedSince = nil
            return nil
        }
        let offset = audio - video
        // When the sound starts late after a clock reset, snapping it to
        // the boundary can erase real silence. Require both the shift and
        // its effect for the entire hold. Subtracting the shift recovers
        // the source spacing. Interleave alone has no shift, while mapping
        // two independent clocks together leaves no output divergence.
        if let shift = copyShift, abs(shift) >= 0.5, abs(offset - shift) <= 0.15 {
            let since = shiftedSince ?? video
            shiftedSince = since
            if video - since >= Self.divergenceHoldSeconds { return .outOfStep(seconds: offset) }
        } else {
            shiftedSince = nil
        }
        guard abs(offset) > Self.divergenceSeconds else {
            outOfStepSince = nil
            return nil
        }
        let since = outOfStepSince ?? video
        outOfStepSince = since
        return video - since >= Self.divergenceHoldSeconds ? .outOfStep(seconds: offset) : nil
    }

    /// The sound left the source and nothing says where it went: the picture plays on over silence, and
    /// starvation stops being a verdict until sound comes back.
    mutating func acceptStarvation() {
        starvationAccepted = true
    }

    /// Sound the producer cannot follow turned up: starvation is a verdict again.
    mutating func withdrawStarvationAcceptance() {
        starvationAccepted = false
    }

    /// A seam: both streams start over on the rebased timeline. Whether sound had flowed is kept, so
    /// sound that never comes back after the seam still counts as starved.
    mutating func reset() {
        outOfStepSince = nil
        shiftedSince = nil
        copyShift = nil
        lastAudioEnd = nil
        audioWrittenAtVideo = nil
    }
}
