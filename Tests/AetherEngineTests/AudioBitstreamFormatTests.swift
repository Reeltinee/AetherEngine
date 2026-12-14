import Testing
import AetherLibavcodec
@testable import AetherEngine

/// A live channel can change its audio codec on the same PID (an upstream proxy moving to another
/// provider), and only the packet headers say so. The headers below are the first bytes of real
/// frames from ffmpeg's encoders.
@Suite("Audio bitstream format: codec changes read from the packets")
struct AudioBitstreamFormatTests {
    static let ac3Stereo: [UInt8] = [0x0B, 0x77, 0xEF, 0x07, 0x0C, 0x40, 0x43, 0xE1]
    static let ac3Surround: [UInt8] = [0x0B, 0x77, 0x68, 0xF3, 0x14, 0x40, 0xEB, 0xF8]
    static let ac3Mono: [UInt8] = [0x0B, 0x77, 0x48, 0x0D, 0x0C, 0x40, 0x2F, 0x84]
    static let eac3: [UInt8] = [0x0B, 0x77, 0x00, 0xBF, 0x34, 0x87, 0xC0, 0x00]
    static let aacLC48k: [UInt8] = [0xFF, 0xF1, 0x4C, 0x80, 0x03, 0x9F, 0xFC, 0xDC]
    static let aac24k: [UInt8] = [0xFF, 0xF1, 0x58, 0x80, 0x4D, 0x5F, 0xFC, 0xDC]
    static let mp2: [UInt8] = [0xFF, 0xFD, 0xE4, 0xC4, 0xDB, 0xBC, 0xBC, 0xBB]

    static func sniff(_ bytes: [UInt8]) -> AudioBitstreamFormat? {
        bytes.withUnsafeBytes { AudioBitstreamFormat.sniff($0) }
    }

    @Test("each header reads as its codec, with AC-3's rate and channels and ADTS's config")
    func sniffsHeaders() {
        #expect(Self.sniff(Self.ac3Stereo) == .ac3(sampleRate: 48000, channels: 2))
        #expect(Self.sniff(Self.ac3Surround) == .ac3(sampleRate: 48000, channels: 6))
        #expect(Self.sniff(Self.ac3Mono) == .ac3(sampleRate: 48000, channels: 1))
        #expect(Self.sniff(Self.eac3) == .eac3(sampleRate: 48000, channels: 2, samplesPerFrame: 1536))
        #expect(Self.sniff(Self.aacLC48k) == .adts(objectType: 2, samplingIndex: 3, channelConfiguration: 2))
        #expect(Self.sniff(Self.aac24k) == .adts(objectType: 2, samplingIndex: 6, channelConfiguration: 2))
        #expect(Self.sniff(Self.mp2) == .mpegAudio(layer: 2))
    }

    @Test("bytes that start no frame read as nothing")
    func unreadable() {
        #expect(Self.sniff([0x00, 0x00, 0x01, 0xC0, 0x00, 0x10, 0x80]) == nil)
        #expect(Self.sniff([0x0B, 0x77, 0x00]) == nil)          // too short
        #expect(Self.sniff([0x0B, 0x77, 0, 0, 0xC0, 0x40, 0x43]) == nil) // AC-3 fscod 3 is reserved
        #expect(Self.sniff([0x56, 0xE0, 0x20, 0x00, 0x00, 0x00, 0x00]) == nil) // LATM is not read
    }

    @Test("the decoder each family needs")
    func codecIDs() {
        #expect(Self.sniff(Self.ac3Stereo)?.codecID == AV_CODEC_ID_AC3)
        #expect(Self.sniff(Self.eac3)?.codecID == AV_CODEC_ID_EAC3)
        #expect(Self.sniff(Self.aacLC48k)?.codecID == AV_CODEC_ID_AAC)
        #expect(Self.sniff(Self.mp2)?.codecID == AV_CODEC_ID_MP2)
        #expect(AudioBitstreamFormat.family(of: AV_CODEC_ID_MP3) == .mpegAudio)
        #expect(AudioBitstreamFormat.family(of: AV_CODEC_ID_FLAC) == nil)
    }

    @Test("a family change confirms after three packets, and a matching packet in between resets it")
    func gateConfirmsAfterThree() {
        var gate = AudioFormatChangeGate(declaredCodec: AV_CODEC_ID_AC3, strict: false)
        let ac3 = Self.sniff(Self.ac3Stereo), aac = Self.sniff(Self.aacLC48k)
        #expect(gate.observe(ac3) == nil)
        #expect(gate.observe(aac) == nil)
        #expect(gate.observe(aac) == nil)
        #expect(gate.observe(ac3) == nil)   // the old format again: no change
        #expect(gate.observe(aac) == nil)
        #expect(gate.observe(nil) == nil)   // an unreadable packet neither counts nor resets
        #expect(gate.observe(aac) == nil)
        #expect(gate.observe(aac) == aac)
        #expect(gate.bound == aac)
        #expect(gate.observe(aac) == nil)   // bound now
    }

    @Test("a codec outside the read families is never gated, though FLAC's frame sync reads as ADTS")
    func flacIsNotGated() {
        // The first bytes of a FLAC frame from ffmpeg's encoder: sync FF F8.
        let flacFrame: [UInt8] = [0xFF, 0xF8, 0x69, 0x08, 0x00, 0x08, 0x8E, 0x00]
        var gate = AudioFormatChangeGate(declaredCodec: AV_CODEC_ID_FLAC, strict: true)
        for _ in 0..<5 { #expect(gate.observe(Self.sniff(flacFrame)) == nil) }
        #expect(gate.bound == nil)
    }

    @Test("a first frame that matches the container clears a half-counted candidate")
    func initialBindClears() {
        var gate = AudioFormatChangeGate(declaredCodec: AV_CODEC_ID_AC3, strict: false)
        let ac3 = Self.sniff(Self.ac3Stereo), aac = Self.sniff(Self.aacLC48k)
        #expect(gate.observe(aac) == nil)
        #expect(gate.observe(aac) == nil)
        #expect(gate.observe(ac3) == nil)   // binds AC-3; the two AAC packets no longer count
        #expect(gate.observe(aac) == nil)
        #expect(gate.observe(aac) == nil)
        #expect(gate.observe(aac) == aac)
    }

    @Test("E-AC-3 reads its rate, channels and frame length; reduced-rate frames halve the rate")
    func eac3Fields() {
        // fscod 3 with fscod2 1 (22.05 kHz), acmod 7 with the LFE: 5.1.
        let reduced: [UInt8] = [0x0B, 0x77, 0x00, 0xBF, 0xDF, 0x87, 0xC0, 0x00]
        #expect(Self.sniff(reduced) == .eac3(sampleRate: 22050, channels: 6, samplesPerFrame: 1536))
        // numblkscod 0: one block per frame.
        let oneBlock: [UInt8] = [0x0B, 0x77, 0x00, 0xBF, 0x04, 0x87, 0xC0, 0x00]
        #expect(Self.sniff(oneBlock) == .eac3(sampleRate: 48000, channels: 2, samplesPerFrame: 256))
    }

    @Test("frames that contradict the container from the first packet count as a change")
    func declaredMismatch() {
        var gate = AudioFormatChangeGate(declaredCodec: AV_CODEC_ID_AC3, strict: false)
        let aac = Self.sniff(Self.aacLC48k)
        #expect(gate.observe(aac) == nil)
        #expect(gate.observe(aac) == nil)
        #expect(gate.observe(aac) == aac)
    }

    @Test("a decoder follows rate changes inside AAC on its own; a stream copy does not")
    func strictness() {
        let lc = Self.sniff(Self.aacLC48k), low = Self.sniff(Self.aac24k)
        var loose = AudioFormatChangeGate(declaredCodec: AV_CODEC_ID_AAC, strict: false)
        var strict = AudioFormatChangeGate(declaredCodec: AV_CODEC_ID_AAC, strict: true)
        _ = loose.observe(lc); _ = strict.observe(lc)
        var looseChanged: AudioBitstreamFormat?, strictChanged: AudioBitstreamFormat?
        for _ in 0..<3 {
            looseChanged = loose.observe(low) ?? looseChanged
            strictChanged = strict.observe(low) ?? strictChanged
        }
        #expect(looseChanged == nil)
        #expect(strictChanged == low)
    }

    @Test("AC-3 channel changes stay with the layout path, even on a strict gate")
    func ac3LayoutIsNotACodecChange() {
        var gate = AudioFormatChangeGate(declaredCodec: AV_CODEC_ID_AC3, strict: true)
        _ = gate.observe(Self.sniff(Self.ac3Surround))
        for _ in 0..<5 { #expect(gate.observe(Self.sniff(Self.ac3Stereo)) == nil) }
    }

    @Test("after a change, AC-3, E-AC-3 and AAC-LC at 32 kHz or more stream-copy; HE-AAC-looking and MPEG audio bridge")
    func changedFormatRoute() {
        #expect(HLSVideoEngine.streamCopiesChangedFormat(.ac3(sampleRate: 48000, channels: 6)))
        #expect(HLSVideoEngine.streamCopiesChangedFormat(.eac3(sampleRate: 48000, channels: 6, samplesPerFrame: 1536)))
        #expect(HLSVideoEngine.streamCopiesChangedFormat(.adts(objectType: 2, samplingIndex: 3, channelConfiguration: 2)))
        #expect(HLSVideoEngine.streamCopiesChangedFormat(.adts(objectType: 2, samplingIndex: 5, channelConfiguration: 2)))
        // The CNN capture: Main-signaled at a 24 kHz core, decoding to 48 kHz (implicit SBR).
        #expect(!HLSVideoEngine.streamCopiesChangedFormat(.adts(objectType: 1, samplingIndex: 6, channelConfiguration: 2)))
        #expect(!HLSVideoEngine.streamCopiesChangedFormat(.adts(objectType: 2, samplingIndex: 6, channelConfiguration: 2)))
        #expect(!HLSVideoEngine.streamCopiesChangedFormat(.mpegAudio(layer: 2)))
    }

    @Test("a new audio PID takes over a stream-copied AC-3 or E-AC-3 track with its own codec, and any readable one a bridged track")
    func audioFollowCompatibility() {
        func compatible(_ bytes: [UInt8], _ codec: AVCodecID, bridged: Bool = false) -> Bool {
            bytes.withUnsafeBytes {
                HLSSegmentProducer.audioFollowCompatible($0, boundCodec: codec, bridged: bridged,
                                                         stripsADTS: false, asc: nil)
            }
        }
        #expect(compatible(Self.ac3Surround, AV_CODEC_ID_AC3))
        #expect(compatible(Self.eac3, AV_CODEC_ID_EAC3))
        #expect(!compatible(Self.eac3, AV_CODEC_ID_AC3))
        #expect(!compatible(Self.aacLC48k, AV_CODEC_ID_AC3))
        #expect(compatible(Self.aacLC48k, AV_CODEC_ID_AC3, bridged: true))
        #expect(!compatible([0, 0, 1, 0xC0, 0, 0, 0], AV_CODEC_ID_AC3, bridged: true))
    }
}
