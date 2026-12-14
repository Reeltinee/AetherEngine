import Foundation
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil

/// A live channel's stream-copied audio changed format on the same PID (an upstream proxy moved
/// to another provider: AC-3 to AAC, or AAC-LC at 48 kHz to HE-AAC at a 24 kHz core). The producer
/// saw it in the packet headers and exited (`PumpExitReason.audioFormatChanged`). Here the session
/// builds the audio route for the new format and rebuilds the producer in place: same demuxer, same
/// provider, a discontinuity, and a versioned init whose sample entry describes the new frames.
extension HLSVideoEngine {
    /// Stream copy keeps the formats a live track copies at load: AC-3, E-AC-3 and AAC-LC at 32 kHz
    /// or above. An ADTS track at 24 kHz or below is HE-AAC with implicit SBR as far as the header
    /// can tell, which a synthesized AudioSpecificConfig would mis-signal (`aacRequiresBridge`), so
    /// it and anything else goes through the bridge.
    static func streamCopiesChangedFormat(_ format: AudioBitstreamFormat) -> Bool {
        switch format {
        case .ac3, .eac3:
            return true
        case .adts(let objectType, let samplingIndex, let channelConfiguration):
            guard objectType == 2, (1...6).contains(channelConfiguration),
                  samplingIndex < AudioBitstreamFormat.adtsSampleRates.count else { return false }
            return AudioBitstreamFormat.adtsSampleRates[samplingIndex] >= 32000
        case .mpegAudio:
            return false
        }
    }

    /// Codec parameters for `format`, from the stream's own (time base, language and the rest stay)
    /// with the codec fields the packet header gave.
    static func patchCodecParameters(_ par: UnsafeMutablePointer<AVCodecParameters>, for format: AudioBitstreamFormat) {
        par.pointee.codec_id = format.codecID
        par.pointee.codec_tag = 0
        if par.pointee.extradata != nil { av_freep(&par.pointee.extradata) }
        par.pointee.extradata_size = 0
        var channels: Int32 = 0
        switch format {
        case .ac3(let rate, let ch):
            par.pointee.sample_rate = Int32(rate)
            channels = Int32(ch)
            par.pointee.frame_size = 1536
            par.pointee.profile = -99 // AV_PROFILE_UNKNOWN
        case .eac3(let rate, let ch, let samplesPerFrame):
            par.pointee.sample_rate = Int32(rate)
            channels = Int32(ch)
            par.pointee.frame_size = Int32(samplesPerFrame)
            par.pointee.profile = -99
        case .adts(let objectType, let samplingIndex, let channelConfiguration):
            par.pointee.sample_rate = Int32(AudioBitstreamFormat.adtsSampleRates[samplingIndex])
            channels = channelConfiguration == 7 ? 8 : Int32(channelConfiguration)
            par.pointee.frame_size = 1024
            par.pointee.profile = Int32(objectType - 1)
        case .mpegAudio(let layer):
            par.pointee.frame_size = layer == 1 ? 384 : 1152
            par.pointee.profile = -99
        }
        if channels > 0 {
            av_channel_layout_uninit(&par.pointee.ch_layout)
            av_channel_layout_default(&par.pointee.ch_layout, channels)
        }
    }

    func handleLiveAudioFormatChange(_ prod: HLSSegmentProducer, format: AudioBitstreamFormat) {
        guard isLiveSession, let dem = demuxer, let old = savedAudioConfig, old.bridge == nil,
              sideAudioDemuxer == nil, let stream = dem.stream(at: old.sourceStreamIndex),
              let owned = OwnedCodecParameters(copying: stream.pointee.codecpar) else {
            EngineLog.emit("[HLSVideoEngine] live audio format change to \(format) cannot be rebuilt here; "
                           + "treating it as a muxer failure", category: .session)
            handleLiveMuxerFailure(prod)
            return
        }
        Self.patchCodecParameters(owned.ptr, for: format)
        let timeBase = stream.pointee.time_base
        let config: HLSSegmentProducer.AudioConfig
        let label: String
        if Self.streamCopiesChangedFormat(format) {
            let stripAdts = Self.prepareAACForFMP4(owned.ptr)
            config = HLSSegmentProducer.AudioConfig(
                codecpar: UnsafePointer(owned.ptr), timeBase: timeBase,
                sourceStreamIndex: old.sourceStreamIndex, inputTimeBase: timeBase, sourceTimeBase: timeBase,
                bridge: nil, stripAacAdts: stripAdts, language: old.language)
            label = "\(format) stream copy"
            audioDelivery = .streamCopy
        } else {
            do {
                let bridge = try AudioBridge(srcCodecpar: owned.ptr, srcTimeBase: timeBase,
                                             mode: audioBridgeMode, forcedEncoder: nil, shaping: audioShaping)
                guard let cp = bridge.encoderCodecpar else {
                    bridge.close()
                    throw HLSVideoEngineError.openFailed(reason: "bridge has no encoder parameters")
                }
                config = HLSSegmentProducer.AudioConfig(
                    codecpar: cp, timeBase: bridge.encoderTimeBase,
                    sourceStreamIndex: old.sourceStreamIndex, inputTimeBase: bridge.encoderTimeBase,
                    sourceTimeBase: timeBase, bridge: bridge, language: old.language)
                audioBridge = bridge
                label = "\(format) → \(bridge.outputCodecID == AV_CODEC_ID_EAC3 ? "EAC3" : "FLAC") bridge"
                audioDelivery = .bridged
            } catch {
                EngineLog.emit("[HLSVideoEngine] live audio format change to \(format): no bridge (\(error)); "
                               + "treating it as a muxer failure", category: .session)
                handleLiveMuxerFailure(prod)
                return
            }
        }
        ownedCodecParams.append(owned)
        restartLock.lock()
        savedAudioConfig = config
        // A moov prime belongs to the old format's sample entry (AE#222); the new producer finds its own.
        sessionAudioMoovPrimeFrame = nil
        let rate = Int64(owned.ptr.pointee.sample_rate)
        let frame = Int64(max(owned.ptr.pointee.frame_size, 1))
        if rate > 0, timeBase.num > 0, timeBase.den > 0 {
            audioFallbackDurationPts = max(1, frame * Int64(timeBase.den) / (rate * Int64(timeBase.num)))
        }
        restartLock.unlock()
        audioPipelineDescription = label
        liveAudioFormatChanges += 1
        EngineLog.emit("[HLSVideoEngine] live audio format change #\(liveAudioFormatChanges): \(label); "
                       + "rebuilding the producer in place behind a versioned init", category: .session)
        BlockingWork.detached(priority: .userInitiated) { [weak self] in
            self?.rebuildLiveProducerInPlace(failed: prod, forceVersionedInit: true)
        }
    }
}
