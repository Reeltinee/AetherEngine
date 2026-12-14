import Foundation

/// The software path's PTS-discontinuity fold, per stream. A jump of `thresholdSeconds` or more on a
/// stream's own raw timeline moves that stream's offset by the jump, so everything downstream (decoders,
/// renderers, the DVR ring, the live edge) sees one continuous timeline.
///
/// AE#1053: the fold used to be detected on video packets only and applied to audio in read order. An
/// MPEG-TS splice does not put the two streams' seams at the same byte, so the audio packets read between
/// the video seam and the audio seam landed a whole jump off the clock: on a +347 s spike, the AC-3 read
/// just before the first spiked video packet went to the renderer 347 s ahead and muted the session for
/// good, and the audio that returned before the video did went 347 s into the past. Each stream now finds
/// its own seams. A seam the other stream has already crossed adopts that stream's offset exactly, so a
/// splice that moves both streams keeps them in sync to the tick; a stream whose timestamps jump on their
/// own keeps its own continuity.
struct LiveTimelineFold: Sendable {
    enum Stream: Sendable { case video, audio }

    struct Seam: Equatable, Sendable {
        let stream: Stream
        let previousSeconds: Double
        let rawSeconds: Double
        let offsetSeconds: Double
        /// The offset was taken over from the other stream, which had already crossed this seam.
        let adopted: Bool
        /// The other stream crossed this seam first but had stopped earlier before it, so its estimate
        /// was off by the stretch it missed; it now takes this stream's offset instead.
        var correctedOther = false
        var deltaSeconds: Double { rawSeconds - previousSeconds }
    }

    static let thresholdSeconds = 10.0
    /// How close a seam's own estimate has to come to the other stream's offset to count as the same
    /// seam. The estimate is off by one packet's spacing at most on a clean splice, and two unrelated
    /// seams are at least `thresholdSeconds` apart, so a second leaves room either way.
    static let adoptToleranceSeconds = 1.0
    /// One epoch per seam: a stream whose seam lands within this distance of where the other stream
    /// already is on the raw timeline has joined that stream's epoch, and the two share one offset
    /// however far apart their own estimates are. An estimate assumes its stream ran up to the seam;
    /// one that stopped early (sound that dropped out 2 s before the picture at an outage) is off by
    /// the stretch it missed, and before this kept that as a permanent A/V offset. The shared offset
    /// is the estimate of the stream that ran later before the seam. Half the seam threshold: two
    /// streams on one clock land within the interleave skew of each other, and two streams on
    /// different epochs are a seam apart.
    static let sharedEpochToleranceSeconds = thresholdSeconds / 2
    /// How much later one stream has to have run before a seam for its estimate to replace the one
    /// the other stream crossed with. Under this, the first stream's offset stands (a clean splice).
    static let laterRunToleranceSeconds = 0.25

    private struct Track {
        var previousRaw = Double.nan
        var interval = 0.0
        var offset = 0.0
        /// The raw time this stream had reached when it crossed its latest seam, and where it landed.
        var seamFromRaw = Double.nan
        var seamToRaw = Double.nan
    }

    private var video = Track()
    private var audio = Track()

    /// Seams logged per session. A chunked archive seams every minute or two and each seam now logs
    /// once per stream, so the cap keeps a pathological source from flooding the log.
    static let loggedSeamCap = 40

    static func logLine(_ seam: Seam, number: Int, route: String) -> String {
        "[SWHost] PTS discontinuity #\(number) (\(route), \(seam.stream == .video ? "video" : "audio")): "
            + "prevPts=\(String(format: "%.2f", seam.previousSeconds))s "
            + "rawPts=\(String(format: "%.2f", seam.rawSeconds))s "
            + "delta=\(String(format: "%.2f", seam.deltaSeconds))s -> "
            + "offset=\(String(format: "%.2f", seam.offsetSeconds))s"
            + (seam.adopted ? " (adopted from the other stream)" : "")
            + (seam.correctedOther ? " (the other stream, which stopped earlier, takes this offset)" : "")
            + " (timeline held continuous)"
            + (number == loggedSeamCap ? " [further seams unlogged]" : "")
    }

    /// libavformat classifies an MPEG-TS whose first timestamp sits within 60 s before the 33-bit wrap
    /// as `AV_PTS_WRAP_SUB_OFFSET` and hands every pre-wrap packet out 2^33 ticks low: an ordinary live
    /// join that starts tens of seconds below zero. The software host's join, clock and live edge assume
    /// a timeline above zero and stalled there with the clock never moving. Lifting such packets back by
    /// the wrap puts the join on the source's own clock, and the wrap itself then reaches the fold as one
    /// ordinary backward seam.
    ///
    /// One per stream, because the decision is a run's, not a packet's: a decode time a second or more
    /// below zero starts lifting, every negative timestamp after it is lifted too (so the run never
    /// splits where it crosses a cutoff, and reordered presentation times near it stay together), and
    /// the first decode time at or above zero, the wrap, ends it. A stream that really starts at zero
    /// can carry a decode time a frame or two below it, which never starts a lift.
    struct WrapOffsetLift: Sendable {
        let wrapTicks: Int64
        let timeBaseSeconds: Double
        private(set) var lifting = false

        init(wrapTicks: Int64, timeBaseSeconds: Double) {
            self.wrapTicks = wrapTicks
            self.timeBaseSeconds = timeBaseSeconds
        }

        /// The (pts, dts) pair to use.
        mutating func lift(pts: Int64, dts: Int64) -> (pts: Int64, dts: Int64) {
            guard wrapTicks > 0, timeBaseSeconds > 0 else { return (pts, dts) }
            // Decode order is monotonic; presentation order is not.
            let order = dts != Int64.min ? dts : pts
            guard order != Int64.min else { return (pts, dts) }
            if order >= 0 {
                lifting = false
            } else if !lifting, order > -wrapTicks, Double(order) * timeBaseSeconds <= -1 {
                lifting = true
            }
            guard lifting else { return (pts, dts) }
            func lifted(_ t: Int64) -> Int64 { t != Int64.min && t < 0 && t > -wrapTicks ? t + wrapTicks : t }
            return (lifted(pts), lifted(dts))
        }
    }

    func offsetSeconds(for stream: Stream) -> Double {
        stream == .video ? video.offset : audio.offset
    }

    /// Feeds one packet's raw presentation time (seconds) and returns the seam it opened, if any.
    @discardableResult
    mutating func observe(_ stream: Stream, rawSeconds: Double) -> Seam? {
        guard rawSeconds.isFinite else { return nil }
        var track = stream == .video ? video : audio
        let other = stream == .video ? audio : video
        defer {
            track.previousRaw = rawSeconds
            if stream == .video { video = track } else { audio = track }
        }
        guard !track.previousRaw.isNaN else {
            // A stream's first packet starts on whatever axis the other one already folded onto, which is
            // what a single shared offset gave it before.
            track.offset = other.offset
            return nil
        }
        let delta = rawSeconds - track.previousRaw
        guard abs(delta) >= Self.thresholdSeconds else {
            if delta > 0 { track.interval = delta }
            return nil
        }
        let expected = track.previousRaw + track.interval
        let estimate = track.offset + (rawSeconds - expected)
        let landsOnOther = !other.previousRaw.isNaN
            && abs(rawSeconds - other.previousRaw) < Self.sharedEpochToleranceSeconds
        var adopted = !other.previousRaw.isNaN
            && (landsOnOther || abs(estimate - other.offset) < Self.adoptToleranceSeconds)
        var correctedOther = false
        // Estimates within `adoptToleranceSeconds` are one clean splice: the first crosser's offset stands.
        if landsOnOther, !other.seamToRaw.isNaN,
           abs(rawSeconds - other.seamToRaw) < Self.sharedEpochToleranceSeconds,
           abs(estimate - other.offset) >= Self.adoptToleranceSeconds,
           track.previousRaw > other.seamFromRaw + Self.laterRunToleranceSeconds {
            // The other stream crossed first, but it had stopped earlier: this stream's estimate is the
            // truer one for the shared epoch. The other's packets from here on move with it.
            adopted = false
            correctedOther = true
            if stream == .video { audio.offset = estimate } else { video.offset = estimate }
        }
        track.seamFromRaw = track.previousRaw
        track.seamToRaw = rawSeconds
        track.offset = adopted ? other.offset : estimate
        return Seam(stream: stream, previousSeconds: track.previousRaw, rawSeconds: rawSeconds,
                    offsetSeconds: track.offset, adopted: adopted, correctedOther: correctedOther)
    }
}
