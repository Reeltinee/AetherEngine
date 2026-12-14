import AetherLibavcodec

/// What a compressed audio packet's own header says it carries, independent of what the
/// container declared. A live MPEG-TS channel can change its audio codec on the same PID when an
/// upstream proxy moves to another provider (AC-3 to AAC, or AAC-LC at 48 kHz to HE-AAC at a
/// 24 kHz core), and the demuxer's codec parameters follow only if the PMT says so. The packet
/// bytes always do, so the paths that copy or decode live audio read them.
enum AudioBitstreamFormat: Equatable, Sendable, CustomStringConvertible {
    /// AC-3 (bsid 0...10): sample rate and channels including the LFE.
    case ac3(sampleRate: Int, channels: Int)
    /// E-AC-3 (bsid 11...16): sample rate, channels including the LFE, and samples per frame.
    case eac3(sampleRate: Int, channels: Int, samplesPerFrame: Int)
    /// AAC in ADTS: the AudioSpecificConfig fields the header carries.
    case adts(objectType: Int, samplingIndex: Int, channelConfiguration: Int)
    /// MPEG-1/2 audio, layer 1, 2 or 3.
    case mpegAudio(layer: Int)

    /// The codec family, which is what decides the decoder.
    enum Family: Sendable, Equatable { case ac3, eac3, aac, mpegAudio }

    var family: Family {
        switch self {
        case .ac3: return .ac3
        case .eac3: return .eac3
        case .adts: return .aac
        case .mpegAudio: return .mpegAudio
        }
    }

    /// The decoder for this family. MPEG audio layer 3 is MP3, layers 1 and 2 decode as MP2.
    var codecID: AVCodecID {
        switch self {
        case .ac3: return AV_CODEC_ID_AC3
        case .eac3: return AV_CODEC_ID_EAC3
        case .adts: return AV_CODEC_ID_AAC
        case .mpegAudio(let layer): return layer == 3 ? AV_CODEC_ID_MP3 : AV_CODEC_ID_MP2
        }
    }

    /// The family a container's codec id belongs to, nil for codecs this type does not read.
    static func family(of codecID: AVCodecID) -> Family? {
        switch codecID {
        case AV_CODEC_ID_AC3: return .ac3
        case AV_CODEC_ID_EAC3: return .eac3
        case AV_CODEC_ID_AAC: return .aac
        case AV_CODEC_ID_MP1, AV_CODEC_ID_MP2, AV_CODEC_ID_MP3: return .mpegAudio
        default: return nil
        }
    }

    var description: String {
        switch self {
        case .ac3(let rate, let channels): return "AC-3 \(rate) Hz \(channels) ch"
        case .eac3(let rate, let channels, _): return "E-AC-3 \(rate) Hz \(channels) ch"
        case .adts(let ot, let si, let cc):
            let rate = si < Self.adtsSampleRates.count ? Self.adtsSampleRates[si] : 0
            return "AAC (object type \(ot)) \(rate) Hz config \(cc)"
        case .mpegAudio(let layer): return "MPEG audio layer \(layer)"
        }
    }

    static let adtsSampleRates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050,
                                  16000, 12000, 11025, 8000, 7350]
    private static let ac3SampleRates = [48000, 44100, 32000]
    /// Full-bandwidth channels per acmod; the LFE bit adds one.
    private static let ac3Channels = [2, 1, 2, 3, 3, 4, 4, 5]

    /// Reads the header at the start of `bytes`. Nil when the bytes start with none of the
    /// formats above (LATM, a continuation, a damaged frame).
    static func sniff(_ bytes: UnsafeRawBufferPointer) -> AudioBitstreamFormat? {
        guard bytes.count >= 7 else { return nil }
        let b0 = bytes[0], b1 = bytes[1]
        if b0 == 0x0B, b1 == 0x77 {
            let bsid = Int(bytes[5] >> 3)
            if bsid > 10 {
                guard bsid <= 16 else { return nil }
                // strmtyp(2) substreamid(3) frmsiz(11), then fscod(2) numblkscod-or-fscod2(2) acmod(3) lfeon(1).
                let fscod = Int(bytes[4] >> 6), code = Int((bytes[4] >> 4) & 0x03)
                let acmod = Int((bytes[4] >> 1) & 0x07), lfe = Int(bytes[4] & 0x01)
                let rate: Int, blocks: Int
                if fscod == 3 {
                    guard code < 3 else { return nil }
                    rate = ac3SampleRates[code] / 2
                    blocks = 6
                } else {
                    rate = ac3SampleRates[fscod]
                    blocks = [1, 2, 3, 6][code]
                }
                return .eac3(sampleRate: rate, channels: ac3Channels[acmod] + lfe, samplesPerFrame: blocks * 256)
            }
            let fscod = Int(bytes[4] >> 6)
            guard fscod < 3 else { return nil }
            // bsmod(3) after bsid, then acmod(3); the LFE bit sits after the optional mix fields.
            let acmod = Int(bytes[6] >> 5)
            var bit = 3 // bits of byte 6 used by acmod
            if acmod & 0x1 != 0 && acmod != 1 { bit += 2 } // cmixlev
            if acmod & 0x4 != 0 { bit += 2 }               // surmixlev
            if acmod == 2 { bit += 2 }                     // dsurmod
            let lfeByte = 6 + bit / 8, lfeShift = 7 - bit % 8
            guard lfeByte < bytes.count else { return nil }
            let lfe = Int(bytes[lfeByte] >> lfeShift) & 1
            return .ac3(sampleRate: ac3SampleRates[fscod], channels: ac3Channels[acmod] + lfe)
        }
        // FLAC's frame sync (FF F8, FF F9) also reads as an ADTS header, so a gate never runs on a codec
        // outside these families (`AudioFormatChangeGate` stays off without a declared family).
        if b0 == 0xFF, b1 & 0xF0 == 0xF0, b1 & 0x06 == 0 {
            let profile = Int(bytes[2] >> 6)
            let samplingIndex = Int((bytes[2] >> 2) & 0x0F)
            guard samplingIndex < adtsSampleRates.count else { return nil }
            let channels = Int(((bytes[2] & 0x01) << 2) | (bytes[3] >> 6))
            return .adts(objectType: profile + 1, samplingIndex: samplingIndex, channelConfiguration: channels)
        }
        if b0 == 0xFF, b1 & 0xE0 == 0xE0, b1 & 0x06 != 0 {
            // Version bits 01 are reserved; bitrate index 15 and sample rate index 3 are invalid.
            guard b1 & 0x18 != 0x08, bytes[2] >> 4 != 0x0F, (bytes[2] >> 2) & 0x03 != 3 else { return nil }
            return .mpegAudio(layer: 4 - Int((b1 >> 1) & 0x03))
        }
        return nil
    }
}

/// Confirms a mid-stream audio format change from packet headers. A change counts once
/// `confirmPackets` packets in a row read as the same new format; a packet that matches the bound
/// format resets the count, and a packet whose header cannot be read neither counts nor resets.
/// `strict` compares every header field (a stream copy has to, because the sample entry was written
/// from them); otherwise only the codec family counts (a decoder follows parameter changes inside a
/// family on its own).
struct AudioFormatChangeGate: Sendable {
    static let confirmPackets = 3

    let strict: Bool
    private(set) var bound: AudioBitstreamFormat?
    /// The container's family, used until the first readable packet binds a format.
    private let declaredFamily: AudioBitstreamFormat.Family?
    private var candidate: AudioBitstreamFormat?
    private var candidateCount = 0

    init(declaredCodec: AVCodecID, strict: Bool) {
        self.strict = strict
        self.declaredFamily = AudioBitstreamFormat.family(of: declaredCodec)
    }

    private func same(_ a: AudioBitstreamFormat, _ b: AudioBitstreamFormat) -> Bool {
        if strict {
            // Channels inside AC-3 and E-AC-3 are the layout path's business (dac3/dec3 follow the frames).
            if case .ac3 = a, case .ac3 = b { return true }
            if case .eac3 = a, case .eac3 = b { return true }
            return a == b
        }
        return a.family == b.family
    }

    /// Feeds one packet's sniffed header. Returns the new format when this packet confirms a change;
    /// the gate is then bound to it.
    mutating func observe(_ format: AudioBitstreamFormat?) -> AudioBitstreamFormat? {
        // A codec outside the families read here (FLAC, PCM, Opus) is never gated: its bytes can look like
        // one of them (FLAC's sync is an ADTS header) and nothing here could follow it anyway.
        guard let format, let declaredFamily else { return nil }
        if bound == nil {
            if declaredFamily != format.family {
                // The container said one thing and the first frames say another: that is a change
                // from what the decoder or the sample entry was built for.
                return advance(format)
            }
            bound = format
            candidate = nil
            candidateCount = 0
            return nil
        }
        if let bound, same(bound, format) {
            candidate = nil
            candidateCount = 0
            return nil
        }
        return advance(format)
    }

    private mutating func advance(_ format: AudioBitstreamFormat) -> AudioBitstreamFormat? {
        if let candidate, same(candidate, format) {
            candidateCount += 1
        } else {
            candidate = format
            candidateCount = 1
        }
        guard candidateCount >= Self.confirmPackets else { return nil }
        bound = format
        candidate = nil
        candidateCount = 0
        return format
    }
}
