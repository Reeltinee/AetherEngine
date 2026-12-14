import Testing
@testable import AetherEngine

/// AE#1053: the software fold finds each stream's seams on that stream's own timestamps. The read
/// orders below are the shape of an MPEG-TS splice, where the two streams cross a seam at different
/// bytes, so a packet of one stream is read between the other stream's seam and its own.
@Suite("Live timeline fold per stream")
struct LiveTimelineFoldTests {

    private struct Packet {
        let stream: LiveTimelineFold.Stream
        let raw: Double
    }

    /// Video at 30 fps and AC-3 at 32 ms, interleaved by raw time, with `shift` added to every
    /// packet whose raw time sits in `spike`, the way a TS source stamps a short run of packets ahead.
    private static func readOrder(until end: Double, shiftedIn spike: Range<Double>? = nil,
                                  by shift: Double = 0, audioLagSeconds: Double = 0) -> [Packet] {
        var packets: [(order: Double, packet: Packet)] = []
        var t = 0.0
        while t < end {
            packets.append((t, Packet(stream: .video, raw: t)))
            t += 1.0 / 30
        }
        t = 0
        while t < end {
            // A muxer that puts audio ahead of or behind the picture in the byte stream: the read
            // position of an audio packet is its time plus the lag.
            packets.append((t + audioLagSeconds, Packet(stream: .audio, raw: t)))
            t += 0.032
        }
        return packets.sorted { $0.order < $1.order }.map { entry in
            guard let spike, spike.contains(entry.order) else { return entry.packet }
            return Packet(stream: entry.packet.stream, raw: entry.packet.raw + shift)
        }
    }

    /// Folded times per stream, in read order.
    private static func fold(_ packets: [Packet]) -> (video: [Double], audio: [Double], seams: [LiveTimelineFold.Seam]) {
        var fold = LiveTimelineFold()
        var video: [Double] = [], audio: [Double] = [], seams: [LiveTimelineFold.Seam] = []
        for packet in packets {
            if let seam = fold.observe(packet.stream, rawSeconds: packet.raw) { seams.append(seam) }
            let folded = packet.raw - fold.offsetSeconds(for: packet.stream)
            if packet.stream == .video { video.append(folded) } else { audio.append(folded) }
        }
        return (video, audio, seams)
    }

    private static func largestStep(_ times: [Double]) -> Double {
        zip(times, times.dropFirst()).map { abs($1 - $0) }.max() ?? 0
    }

    @Test("a +347 s spike whose audio edges straddle the video edges keeps both streams on the clock",
          arguments: [-0.3, 0, 0.3])
    func spikeStraddlingTheVideoSeam(audioLag: Double) {
        // The reporter's shape: a run of packets stamped 347 s ahead, then the original timeline.
        let packets = Self.readOrder(until: 20, shiftedIn: 10..<10.7, by: 347, audioLagSeconds: audioLag)
        let result = Self.fold(packets)
        #expect(Self.largestStep(result.video) < 0.1)
        #expect(Self.largestStep(result.audio) < 0.1)
        #expect(result.audio.allSatisfy { $0 > -0.1 && $0 < 20.1 })
        #expect(result.seams.count == 4)
    }

    @Test("a splice that moves both streams by the same amount keeps them in sync to the tick")
    func spliceAdoptsTheOtherStreamsOffset() {
        // A real seam (no return): every packet from 10 s on is 5000 s later on the raw timeline.
        let packets = Self.readOrder(until: 20, shiftedIn: 10..<100, by: 5000, audioLagSeconds: 0.25)
        var fold = LiveTimelineFold()
        for packet in packets { fold.observe(packet.stream, rawSeconds: packet.raw) }
        #expect(fold.offsetSeconds(for: .video) == fold.offsetSeconds(for: .audio))
        let result = Self.fold(packets)
        #expect(result.seams.filter(\.adopted).count == 1)
    }

    @Test("a stream that starts after the other has folded joins it on the folded axis")
    func lateStreamStartsOnTheFoldedAxis() {
        var fold = LiveTimelineFold()
        fold.observe(.video, rawSeconds: 1.0)
        fold.observe(.video, rawSeconds: 1.033)
        fold.observe(.video, rawSeconds: 900.0)
        let offset = fold.offsetSeconds(for: .video)
        #expect(offset > 898 && offset < 899)
        fold.observe(.audio, rawSeconds: 900.01)
        #expect(fold.offsetSeconds(for: .audio) == offset)
    }

    @Test("sound that stopped before the picture at a seam rejoins the picture's epoch, not its own estimate",
          arguments: [(12.0, false), (-335.0, false), (12.0, true), (-335.0, true)])
    func soundStoppingEarlyKeepsSync(jump: Double, soundFirst: Bool) {
        // The outage shape the antenna channels show: the sound stops 2 s before the picture, then
        // both come back on a clock that jumped (a gap with the clock running on, or a rewind).
        let base = 1000.0
        var packets: [Packet] = []
        var t = 0.0
        while t < 14 { packets.append(Packet(stream: .video, raw: base + t)); t += 1.0 / 30 }
        t = 0
        while t < 12 { packets.append(Packet(stream: .audio, raw: base + t)); t += 0.032 }
        packets.sort { $0.raw < $1.raw }
        // Both streams resume where the picture's clock jumped to.
        let resume = base + 14 + jump
        var after: [Packet] = []
        t = 0
        while t < 6 {
            // Either stream can cross first: the sound's estimate is the wrong one either way.
            let pair = [Packet(stream: .video, raw: resume + t), Packet(stream: .audio, raw: resume + t)]
            after += soundFirst ? pair.reversed() : pair
            t += 1.0 / 30
        }
        var fold = LiveTimelineFold()
        for packet in packets { fold.observe(packet.stream, rawSeconds: packet.raw) }
        let before = fold.offsetSeconds(for: .video)
        for packet in after { fold.observe(packet.stream, rawSeconds: packet.raw) }
        #expect(abs(fold.offsetSeconds(for: .video) - fold.offsetSeconds(for: .audio)) < 0.001)
        // The picture ran to the seam, so its own continuity holds: one frame's spacing past 14 s.
        #expect(abs(fold.offsetSeconds(for: .video) - (before + jump)) < 0.05)
    }

    @Test("a stream that jumps by itself, far from the other, keeps its own continuity")
    func loneJumpKeepsItsOwnOffset() {
        var fold = LiveTimelineFold()
        for i in 0..<60 {
            fold.observe(.video, rawSeconds: Double(i) / 30)
            fold.observe(.audio, rawSeconds: Double(i) / 30)
        }
        // Only the audio leaps 600 s; the picture stays where it was.
        let seam = fold.observe(.audio, rawSeconds: 602)
        #expect(seam?.adopted == false)
        #expect(fold.offsetSeconds(for: .video) == 0)
        #expect(abs(fold.offsetSeconds(for: .audio) - 600) < 0.1)
    }

    @Test("a join just before the 33-bit wrap is lifted back onto the source clock, and the wrap seams")
    func wrapOffsetJoin() {
        let wrap = Int64(1) << 33, tb = 1.0 / 90000
        var lift = LiveTimelineFold.WrapOffsetLift(wrapTicks: wrap, timeBaseSeconds: tb)
        // libavformat's SUB_OFFSET: 20 s before the wrap reads as -20 s.
        let lifted = lift.lift(pts: -1_800_000, dts: -1_803_003)
        #expect(lifted.pts == wrap - 1_800_000)
        #expect(lifted.dts == wrap - 1_803_003)
        // The fold then sees the wrap as one backward seam and keeps the timeline running.
        var fold = LiveTimelineFold()
        for i in 0..<30 { fold.observe(.video, rawSeconds: Double(wrap - 1_800_000 + Int64(i) * 3003) * tb) }
        let seam = fold.observe(.video, rawSeconds: 0.1)
        #expect(seam != nil)
        #expect(abs(fold.offsetSeconds(for: .video) + Double(wrap) * tb - 19.1) < 0.05)
    }

    @Test("a lifted run stays lifted through the last second before the wrap, with reordered frames, and seams once")
    func wrapOffsetRunSeamsOnce() {
        let wrap = Int64(1) << 33, tb = 1.0 / 90000, frame: Int64 = 3003
        var lift = LiveTimelineFold.WrapOffsetLift(wrapTicks: wrap, timeBaseSeconds: tb)
        var fold = LiveTimelineFold()
        var seams = 0
        // Three seconds from -2 s to +1 s, B-frames: presentation two frames after decode, every other one swapped.
        var dts: Int64 = -180_000
        var i = 0
        while dts < 90_000 {
            let pts = dts + (i % 2 == 0 ? 2 * frame : frame)
            let out = lift.lift(pts: pts, dts: dts)
            if fold.observe(.video, rawSeconds: Double(out.dts) * tb) != nil { seams += 1 }
            if dts < 0 {
                #expect(out.dts == dts + wrap)
                if pts < 0 { #expect(out.pts == pts + wrap) } else { #expect(out.pts == pts) }
            } else {
                #expect(out == (pts: pts, dts: dts))
            }
            dts += frame
            i += 1
        }
        #expect(seams == 1)
        #expect(!lift.lifting)
    }

    @Test("timestamps just below zero, no wrap or nothing to lift, are left alone")
    func wrapOffsetLeavesTheRest() {
        let wrap = Int64(1) << 33, tb = 1.0 / 90000
        // A stream that starts at zero: a decode time two frames below it.
        var startsAtZero = LiveTimelineFold.WrapOffsetLift(wrapTicks: wrap, timeBaseSeconds: tb)
        #expect(startsAtZero.lift(pts: 3003, dts: -6006) == (pts: 3003, dts: -6006))
        #expect(startsAtZero.lift(pts: -6006, dts: -9009) == (pts: -6006, dts: -9009))
        // No wrap (Matroska, or not live).
        var noWrap = LiveTimelineFold.WrapOffsetLift(wrapTicks: 0, timeBaseSeconds: tb)
        #expect(noWrap.lift(pts: -1_800_000, dts: -1_800_000) == (pts: -1_800_000, dts: -1_800_000))
        var missing = LiveTimelineFold.WrapOffsetLift(wrapTicks: wrap, timeBaseSeconds: tb)
        #expect(missing.lift(pts: Int64.min, dts: Int64.min) == (pts: Int64.min, dts: Int64.min))
    }

    @Test("jumps under the threshold are content, not seams")
    func smallJumpsAreLeftAlone() {
        var fold = LiveTimelineFold()
        fold.observe(.audio, rawSeconds: 10)
        #expect(fold.observe(.audio, rawSeconds: 19.9) == nil)
        #expect(fold.observe(.audio, rawSeconds: 15) == nil)
        #expect(fold.offsetSeconds(for: .audio) == 0)
    }
}
