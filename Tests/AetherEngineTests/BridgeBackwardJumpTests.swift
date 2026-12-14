import Testing
import Foundation
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

/// A bridged live track's encoder counter never rewinds. When a seam leaves the sound behind the
/// picture (a splice overlap, or the sound's clock rewinding further than the picture's), the producer
/// hands the bridge a negative `noteTimelineJump`. It used to be ignored, so the sound stayed that much
/// late until the next retune; the bridge now drops that much decoded sound before the encoder.
@Suite("Bridged audio across a backward live jump", .timeLimit(.minutes(3)))
struct BridgeBackwardJumpTests {

    private static func makeWAV(seconds: Double) -> Data {
        let rate = 48_000, channels = 2
        let frames = Int(Double(rate) * seconds)
        var pcm = Data(capacity: frames * channels * 2)
        for n in 0..<frames {
            let v = Int16(9000 * sin(2 * .pi * 440 * Double(n) / Double(rate)))
            for _ in 0..<channels {
                withUnsafeBytes(of: v.littleEndian) { pcm.append(contentsOf: $0) }
            }
        }
        var d = Data()
        func str(_ s: String) { d.append(s.data(using: .ascii)!) }
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        str("RIFF"); u32(UInt32(36 + pcm.count)); str("WAVE")
        str("fmt "); u32(16); u16(1); u16(UInt16(channels)); u32(UInt32(rate))
        u32(UInt32(rate * channels * 2)); u16(UInt16(channels * 2)); u16(16)
        str("data"); u32(UInt32(pcm.count)); d.append(pcm)
        return d
    }

    /// Feeds a continuous `seconds`-long source, calling `noteTimelineJump(delta)` once `at` seconds in,
    /// and returns how many seconds of sound the bridge put out.
    private func outputSeconds(seconds: Double, jumpAt at: Double, delta: Double) throws -> Double {
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(reader: DataIOReader(data: Self.makeWAV(seconds: seconds)))
        let idx = demuxer.audioStreamIndex
        let stream = try #require(demuxer.stream(at: idx))
        let tb = stream.pointee.time_base
        let bridge = try AudioBridge(srcCodecpar: stream.pointee.codecpar, srcTimeBase: tb, mode: .surroundCompat)
        defer { bridge.close() }
        var out: [UnsafeMutablePointer<AVPacket>] = []
        defer {
            for p in out {
                var pp: UnsafeMutablePointer<AVPacket>? = p
                trackedPacketFree(&pp)
            }
        }
        var jumped = false
        while let packet = try demuxer.readPacket() {
            var pp: UnsafeMutablePointer<AVPacket>? = packet
            defer { trackedPacketFree(&pp) }
            guard packet.pointee.stream_index == idx else { continue }
            if !jumped, Double(packet.pointee.pts) * av_q2d(tb) >= at {
                bridge.noteTimelineJump(deltaSeconds: delta)
                jumped = true
            }
            out.append(contentsOf: try bridge.feed(packet: packet))
        }
        out.append(contentsOf: bridge.flush())
        let ticks = out.reduce(Int64(0)) { $0 + $1.pointee.duration }
        return Double(ticks) * av_q2d(bridge.encoderTimeBase)
    }

    @Test("a backward jump drops that much sound, so what follows keeps up with the picture")
    func backwardJumpDropsSound() throws {
        let plain = try outputSeconds(seconds: 4, jumpAt: 1, delta: 0)
        let dropped = try outputSeconds(seconds: 4, jumpAt: 1, delta: -0.5)
        #expect(abs((plain - dropped) - 0.5) < 0.01, "plain \(plain) s, after the jump \(dropped) s")
    }

    @Test("a backward jump past the cap drops only the cap")
    func backwardJumpIsCapped() throws {
        let plain = try outputSeconds(seconds: 6, jumpAt: 1, delta: 0)
        let dropped = try outputSeconds(seconds: 6, jumpAt: 1, delta: -40)
        #expect(abs((plain - dropped) - AudioBridge.maxTimelineDropSeconds) < 0.01,
                "plain \(plain) s, after the jump \(dropped) s")
    }

    @Test("the producer keeps what a capped drop left over, so the next seam measures it again")
    func cappedShiftKeepsTheRest() {
        let tb = 1.0 / 90000
        // Asked for -40 s, the bridge applied -3 s: the shift moves 3 s of the way.
        let from: Int64 = 9_000_000, toward = from + 3_600_000
        let shift = HLSSegmentProducer.shiftAfterBridgeJump(
            from: from, toward: toward, requestedTicks: from - toward,
            appliedSeconds: -AudioBridge.maxTimelineDropSeconds, timeBaseSeconds: tb)
        #expect(shift == from + 270_000)
        // All of it applied: the video-derived shift.
        #expect(HLSSegmentProducer.shiftAfterBridgeJump(from: from, toward: from + 45_000, requestedTicks: -45_000,
                                                        appliedSeconds: -0.5, timeBaseSeconds: tb) == from + 45_000)
    }
}
