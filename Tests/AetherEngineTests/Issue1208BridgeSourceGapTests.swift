import Testing
import Foundation
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

/// AE#1208: a bridged track kept its own sample counter across a gap in the source audio. After a
/// 2 s hole in a TrueHD track the E-AC-3 output ran 1.98 s ahead of the picture until the next seek,
/// because the counter only follows the source once per producer run. On VOD the bridge now fills
/// such a gap with silence of its own codec, like `fillAudioHole` does for stream-copied audio.
@Suite("Bridged audio across a source gap", .timeLimit(.minutes(3)))
struct Issue1208BridgeSourceGapTests {

    private static func makeWAV(sampleRate: Int, channels: Int, seconds: Double) -> Data {
        let frames = Int(Double(sampleRate) * seconds)
        var pcm = Data(capacity: frames * channels * 2)
        for n in 0..<frames {
            let v = Int16(9000 * sin(2 * .pi * 440 * Double(n) / Double(sampleRate)))
            for _ in 0..<channels {
                withUnsafeBytes(of: v.littleEndian) { pcm.append(contentsOf: $0) }
            }
        }
        var d = Data()
        func str(_ s: String) { d.append(s.data(using: .ascii)!) }
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        str("RIFF"); u32(UInt32(36 + pcm.count)); str("WAVE")
        str("fmt "); u32(16); u16(1); u16(UInt16(channels)); u32(UInt32(sampleRate))
        u32(UInt32(sampleRate * channels * 2)); u16(UInt16(channels * 2)); u16(16)
        str("data"); u32(UInt32(pcm.count)); d.append(pcm)
        return d
    }

    private final class Fixture {
        let demuxer = Demuxer()
        var packets: [UnsafeMutablePointer<AVPacket>] = []
        var codecpar: UnsafeMutablePointer<AVCodecParameters>!
        var timeBase = AVRational(num: 1, den: 1)

        /// Every packet from `gapAfter` seconds on moves `gapSeconds` later, as if the stretch between
        /// had been lost.
        convenience init(seconds: Double, gapAfter: Double, gapSeconds: Double) throws {
            try self.init(seconds: seconds) { $0 >= gapAfter ? gapSeconds : 0 }
        }

        /// Each packet moves by `shift(its original time)` seconds.
        init(seconds: Double, shift: (Double) -> Double) throws {
            try demuxer.open(reader: DataIOReader(data: makeWAV(sampleRate: 48_000, channels: 2, seconds: seconds)))
            let idx = demuxer.audioStreamIndex
            guard idx >= 0, let stream = demuxer.stream(at: idx) else { throw NSError(domain: "test", code: 1) }
            codecpar = stream.pointee.codecpar
            timeBase = stream.pointee.time_base
            while let packet = try demuxer.readPacket() {
                guard packet.pointee.stream_index == idx else {
                    var p: UnsafeMutablePointer<AVPacket>? = packet
                    trackedPacketFree(&p)
                    continue
                }
                let ticks = Int64((shift(Double(packet.pointee.pts) * av_q2d(timeBase)) / av_q2d(timeBase)).rounded())
                packet.pointee.pts += ticks
                packet.pointee.dts += ticks
                packets.append(packet)
            }
        }

        var lastSourceEnd: Double {
            guard let last = packets.last else { return 0 }
            return Double(last.pointee.pts + last.pointee.duration) * av_q2d(timeBase)
        }

        deinit {
            for p in packets {
                var pp: UnsafeMutablePointer<AVPacket>? = p
                trackedPacketFree(&pp)
            }
            demuxer.close()
        }
    }

    /// Feeds every packet plus the EOF flush and returns where the output ends, in seconds.
    private func outputEnd(_ fixture: Fixture, fillsGaps: Bool, liveLimit: Double? = nil,
                           beforeFeed: (Int, AudioBridge) -> Void = { _, _ in }) throws -> (end: Double, filled: [AudioBridge.FilledGap]) {
        let bridge = try AudioBridge(srcCodecpar: fixture.codecpar, srcTimeBase: fixture.timeBase, mode: .surroundCompat)
        defer { bridge.close() }
        if let liveLimit {
            bridge.setFillsSourceGaps(fillsGaps, upToSeconds: liveLimit)
        } else {
            bridge.setFillsSourceGaps(fillsGaps)
        }
        var out: [UnsafeMutablePointer<AVPacket>] = []
        defer {
            for p in out {
                var pp: UnsafeMutablePointer<AVPacket>? = p
                trackedPacketFree(&pp)
            }
        }
        var filled: [AudioBridge.FilledGap] = []
        for (i, p) in fixture.packets.enumerated() {
            beforeFeed(i, bridge)
            out.append(contentsOf: try bridge.feed(packet: p))
            filled.append(contentsOf: bridge.takeFilledGaps())
        }
        out.append(contentsOf: bridge.flush())
        let last = try #require(out.last)
        let end = Double(last.pointee.pts + last.pointee.duration) * av_q2d(bridge.encoderTimeBase)
        return (end, filled)
    }

    @Test("A gap in the source is filled, so the output still ends where the source does")
    func gapIsFilled() throws {
        let fixture = try Fixture(seconds: 3, gapAfter: 1, gapSeconds: 1)
        let result = try outputEnd(fixture, fillsGaps: true)
        // Within one E-AC-3 frame (32 ms) plus the encoder's priming.
        #expect(abs(result.end - fixture.lastSourceEnd) < 0.05,
                "output ends at \(result.end)s, source at \(fixture.lastSourceEnd)s")
        #expect(result.filled.count == 1)
        let gap = try #require(result.filled.first)
        #expect(abs(gap.from - 1) < 0.03 && abs(gap.to - 2) < 0.03, "filled \(gap.from)-\(gap.to)s")
    }

    @Test("Live fills a lost second (an origin 404) and leaves a seam-sized jump to noteTimelineJump")
    func liveFillsUnderTheSeamThreshold() throws {
        let limit = HLSSegmentProducer.liveAudioHoleLimitSeconds
        let lost = try Fixture(seconds: 3, gapAfter: 1, gapSeconds: 1)
        let filled = try outputEnd(lost, fillsGaps: true, liveLimit: limit)
        #expect(filled.filled.count == 1)
        #expect(abs(filled.end - lost.lastSourceEnd) < 0.05,
                "output ends at \(filled.end)s, source at \(lost.lastSourceEnd)s")
        let seam = try Fixture(seconds: 3, gapAfter: 1, gapSeconds: limit + 3)
        let unfilled = try outputEnd(seam, fillsGaps: true, liveLimit: limit)
        #expect(unfilled.filled.isEmpty)
        #expect(abs(unfilled.end - (seam.lastSourceEnd - limit - 3)) < 0.05)
    }

    @Test("Without the fill the counter runs on")
    func liveKeepsTheCounter() throws {
        let fixture = try Fixture(seconds: 3, gapAfter: 1, gapSeconds: 1)
        let result = try outputEnd(fixture, fillsGaps: false)
        #expect(abs(result.end - (fixture.lastSourceEnd - 1)) < 0.05)
        #expect(result.filled.isEmpty)
    }

    @Test("A gap below the hole threshold is left alone")
    func jitterIsNoGap() throws {
        let fixture = try Fixture(seconds: 3, gapAfter: 1, gapSeconds: 0.1)
        let result = try outputEnd(fixture, fillsGaps: true)
        #expect(result.filled.isEmpty)
    }

    /// AE#1366: a laced Matroska block times only its first TrueHD unit. The producer made up the others a
    /// tick apart, 20 % too fast, and one of those next to a real time looked like a quarter second hole.
    @Test("A time the producer made up is never read as a gap, one the source gave still is", arguments: [true, false])
    func madeUpTimesAreNoGap(marked: Bool) throws {
        let fixture = try Fixture(seconds: 3, gapAfter: .infinity, gapSeconds: 0)
        let half = Int64((0.5 / av_q2d(fixture.timeBase)).rounded())
        for i in fixture.packets.count / 3..<fixture.packets.count / 3 + 5 {
            fixture.packets[i].pointee.pts += half
            fixture.packets[i].pointee.dts += half
            if marked { SynthesizedAudioTime.mark(fixture.packets[i]) }
        }
        let result = try outputEnd(fixture, fillsGaps: true)
        #expect(result.filled.isEmpty == marked)
        if marked { #expect(abs(result.end - fixture.lastSourceEnd) < 0.05) }
    }

    @Test("Timestamps that drift slowly against the samples are not a gap")
    func driftIsNoGap() throws {
        // 10 % slower timestamps: 0.3 s behind after 3 s, but no single step near a quarter second.
        let fixture = try Fixture(seconds: 3) { $0 * 0.1 }
        let result = try outputEnd(fixture, fillsGaps: true)
        #expect(result.filled.isEmpty)
    }

    @Test("A gap past the bridge's cap is left unfilled, and the next gap is still measured from there")
    func overCapThenGap() throws {
        let cap = AudioBridge.maxGapFillSeconds
        let fixture = try Fixture(seconds: 3) { t in
            (t >= 1 ? cap + 5 : 0) + (t >= 2 ? 1 : 0)
        }
        let result = try outputEnd(fixture, fillsGaps: true)
        #expect(result.filled.count == 1)
        let gap = try #require(result.filled.first)
        #expect(abs((gap.to - gap.from) - 1) < 0.03, "filled \(gap.from)-\(gap.to)s")
    }

    @Test("A noteTimelineJump offset (sequential seam) does not read as a gap")
    func timelineJumpIsNoGap() throws {
        let fixture = try Fixture(seconds: 3, gapAfter: 1, gapSeconds: 1)
        let half = fixture.packets.count / 2
        let result = try outputEnd(fixture, fillsGaps: true) { i, bridge in
            if i == half { bridge.noteTimelineJump(deltaSeconds: 0.5) }
        }
        #expect(result.filled.count == 1)
        // The source's 1 s gap plus the 0.5 s jump, and nothing filled for the jump.
        #expect(abs(result.end - (fixture.lastSourceEnd + 0.5)) < 0.05)
    }

    @Test("Silence kept over a quiet source is not filled again when the sound comes back")
    func keptSilenceIsNotFilledTwice() throws {
        // The sound goes quiet for 2 s after 1 s; the keeper covered 1.5 s of it before it came back.
        let fixture = try Fixture(seconds: 3, gapAfter: 1, gapSeconds: 2)
        let bridge = try AudioBridge(srcCodecpar: fixture.codecpar, srcTimeBase: fixture.timeBase, mode: .surroundCompat)
        defer { bridge.close() }
        bridge.setFillsSourceGaps(true, upToSeconds: HLSSegmentProducer.liveAudioHoleLimitSeconds)
        var out: [UnsafeMutablePointer<AVPacket>] = []
        defer {
            for p in out {
                var pp: UnsafeMutablePointer<AVPacket>? = p
                trackedPacketFree(&pp)
            }
        }
        var kept = false
        for p in fixture.packets {
            if !kept, Double(p.pointee.pts) * av_q2d(fixture.timeBase) >= 2.9 {
                out.append(contentsOf: bridge.keepUpWithSilence(seconds: 1.5))
                kept = true
            }
            out.append(contentsOf: try bridge.feed(packet: p))
            _ = bridge.takeFilledGaps()
        }
        out.append(contentsOf: bridge.flush())
        let last = try #require(out.last)
        let end = Double(last.pointee.pts + last.pointee.duration) * av_q2d(bridge.encoderTimeBase)
        // 1.5 s kept, the other 0.5 s filled: the output still ends where the source does.
        #expect(abs(end - fixture.lastSourceEnd) < 0.05, "output ends at \(end)s, source at \(fixture.lastSourceEnd)s")
    }

    @Test("Late sound inside kept silence is dropped, not encoded after it")
    func lateSoundInsideKeptSilence() throws {
        let fixture = try Fixture(seconds: 3) { _ in 0 }
        let bridge = try AudioBridge(srcCodecpar: fixture.codecpar, srcTimeBase: fixture.timeBase, mode: .surroundCompat)
        defer { bridge.close() }
        bridge.setFillsSourceGaps(true, upToSeconds: HLSSegmentProducer.liveAudioHoleLimitSeconds)
        var out: [UnsafeMutablePointer<AVPacket>] = []
        defer {
            for p in out {
                var pp: UnsafeMutablePointer<AVPacket>? = p
                trackedPacketFree(&pp)
            }
        }
        var kept = false
        for p in fixture.packets {
            if !kept, Double(p.pointee.pts) * av_q2d(fixture.timeBase) >= 1 {
                // The picture ran on and the keeper covered 1-2 s; then the sound for it arrives after all.
                out.append(contentsOf: bridge.keepUpWithSilence(seconds: 1))
                kept = true
            }
            out.append(contentsOf: try bridge.feed(packet: p))
        }
        out.append(contentsOf: bridge.flush())
        let last = try #require(out.last)
        let end = Double(last.pointee.pts + last.pointee.duration) * av_q2d(bridge.encoderTimeBase)
        #expect(abs(end - fixture.lastSourceEnd) < 0.05, "output ends at \(end)s, source at \(fixture.lastSourceEnd)s")
    }

    @Test("On live a forward seam residual re-anchors the channel bridge instead of jumping or filling")
    func liveForwardResidualReanchors() {
        #expect(HLSSegmentProducer.bridgeReanchorsOnJump(live: true, channelBridge: true, deltaSeconds: 1))
        #expect(HLSSegmentProducer.bridgeReanchorsOnJump(live: true, channelBridge: true, deltaSeconds: 30))
        #expect(!HLSSegmentProducer.bridgeReanchorsOnJump(live: true, channelBridge: true, deltaSeconds: 0.1))
        #expect(!HLSSegmentProducer.bridgeReanchorsOnJump(live: true, channelBridge: true, deltaSeconds: -1))
        #expect(!HLSSegmentProducer.bridgeReanchorsOnJump(live: false, channelBridge: true, deltaSeconds: 1))
        #expect(!HLSSegmentProducer.bridgeReanchorsOnJump(live: true, channelBridge: false, deltaSeconds: 1))
    }

    @Test("Sound back from an outage near the picture's time is on the running clock")
    func returnsOnRunningClock() {
        #expect(HLSSegmentProducer.audioReturnsOnRunningClock(outputSeconds: 40.5, pictureSeconds: 41))
        #expect(!HLSSegmentProducer.audioReturnsOnRunningClock(outputSeconds: 28, pictureSeconds: 41))
        #expect(!HLSSegmentProducer.audioReturnsOnRunningClock(outputSeconds: 40, pictureSeconds: .nan))
    }
}
