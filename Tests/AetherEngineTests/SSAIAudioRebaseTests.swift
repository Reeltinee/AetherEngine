// Tests/AetherEngineTests/SSAIAudioRebaseTests.swift
//
// Guards HLSSegmentProducer.seamDerivedAudioShift across SSAI boundaries. Pluto amux ad creatives
// use a different source clock for audio vs video (audio restarts near 2^33, video at 0); copying the
// video shift verbatim offsets audio ~26 h into the future. Values from the device freeze log.
import XCTest
import AetherLibavutil
@testable import AetherEngine

final class SSAIAudioRebaseTests: XCTestCase {

    private let ptsModulus: Int64 = 8_589_934_592 // 2^33, MPEG-TS wrap

    private func audioOutput(srcDts: Int64, shift: Int64) -> Int64 {
        srcDts - shift
    }

    // Bumper -> amux ad creative: video seam at 15_675_000 (90 kHz), audio boundary at 2^33.
    func testAmuxAdAudioLandsOnVideoSeamDespiteDifferentBase() {
        let videoSeamOut: Int64 = 15_675_000
        let audioBoundarySrcDts = ptsModulus // 8_589_934_592, the amux base

        let shift = HLSSegmentProducer.seamDerivedAudioShift(
            audioBoundarySrcDts: audioBoundarySrcDts,
            seamOutAudioTb: videoSeamOut
        )
        let out = audioOutput(srcDts: audioBoundarySrcDts, shift: shift)

        XCTAssertEqual(out, videoSeamOut)
    }

    // Regression: copying video shift verbatim (-15_675_000) offset audio ~2^33 ticks ahead, hanging the renderer.
    func testCopyingVideoShiftVerbatimWouldHangAudio() {
        let videoShift: Int64 = -15_675_000 // from the device log
        let audioBoundarySrcDts = ptsModulus

        let brokenOut = audioOutput(srcDts: audioBoundarySrcDts, shift: videoShift)

        // ~8.6 billion ticks (~26.5 h at 90 kHz) ahead: the hang.
        XCTAssertGreaterThan(brokenOut, ptsModulus)
        let fixedShift = HLSSegmentProducer.seamDerivedAudioShift(
            audioBoundarySrcDts: audioBoundarySrcDts,
            seamOutAudioTb: 15_675_000
        )
        let fixedOut = audioOutput(srcDts: audioBoundarySrcDts, shift: fixedShift)
        XCTAssertLessThan(abs(fixedOut - 15_675_000), 90_000) // within 1 s
    }

    // Shared-base case (content -> bumper, both at 2^33): fix must reproduce legacy result. Log: srcDts 8_590_024_592, seam 15_231_000, old shift 8_574_793_592.
    func testSharedBaseMatchesLegacyShift() {
        let audioBoundarySrcDts: Int64 = 8_590_024_592
        let videoSeamOut: Int64 = 15_231_000

        let shift = HLSSegmentProducer.seamDerivedAudioShift(
            audioBoundarySrcDts: audioBoundarySrcDts,
            seamOutAudioTb: videoSeamOut
        )
        XCTAssertEqual(shift, 8_574_793_592)
        XCTAssertEqual(audioOutput(srcDts: audioBoundarySrcDts, shift: shift), videoSeamOut)
    }

    // A live seam where both streams jumped on one clock: the source's own audio-video spacing at the
    // boundary (1080 ticks, 12 ms, from the matrix's jump-back-335 case) survives instead of being snapped
    // onto the video seam.
    func testSharedClockSeamKeepsTheSourceSpacing() {
        let tb = AVRational(num: 1, den: 90000)
        let videoBoundary: Int64 = 8_885_586_512
        let audioBoundary: Int64 = 8_885_587_592
        let videoSeamOut: Int64 = 1_801_800
        let shift = HLSSegmentProducer.seamDerivedAudioShift(
            audioBoundarySrcDts: audioBoundary, seamOutAudioTb: videoSeamOut,
            videoBoundarySrcAudioTb: videoBoundary, timeBase: tb)
        XCTAssertEqual(audioOutput(srcDts: audioBoundary, shift: shift), videoSeamOut + 1080)
    }

    func testQuietStartOnSharedClockKeepsTheMissingAudioInterval() {
        let tb = AVRational(num: 1, den: 90_000)
        func firstSound(latestPicture: Int64?) -> Int64 {
            let shift = HLSSegmentProducer.seamDerivedAudioShift(
                audioBoundarySrcDts: 240_297, seamOutAudioTb: 900_900,
                videoBoundarySrcAudioTb: 126_000, timeBase: tb,
                latestPictureAudioTb: latestPicture)
            return audioOutput(srcDts: 240_297, shift: shift)
        }
        // The first real sound arrives 1.270 s into the new epoch, beside
        // the picture at 1.201 s. Preserve the gap instead of erasing it.
        XCTAssertEqual(firstSound(latestPicture: 234_108), 900_900 + 114_297)
        XCTAssertEqual(firstSound(latestPicture: 126_000), 900_900)
        XCTAssertEqual(firstSound(latestPicture: nil), 900_900)
        XCTAssertEqual(firstSound(latestPicture: .min), 900_900)
    }

    func testEarlierSoundDoesNotGetDelayedAgainWhenThePictureCatchesUp() {
        let tb = AVRational(num: 1, den: 90_000)
        let picture: Int64 = 4_050_000, continuation: Int64 = 900_900
        let agreed = picture - continuation
        func aligned(_ latest: Int64, _ shift: Int64) -> Bool {
            HLSSegmentProducer.audioAlreadyAligned(
                first: 3_935_817, latest: latest, shift: shift,
                picture: picture, continuation: continuation, timeBase: tb)
        }
        // The two boundaries differ by 1.269 s but the current packets are
        // only 33 ms apart. Both the input and the output must agree.
        XCTAssertTrue(aligned(4_052_937, agreed))
        XCTAssertTrue(aligned(4_052_937, agreed + 1_920))
        XCTAssertFalse(aligned(3_935_817, agreed))
        XCTAssertFalse(aligned(4_052_937, agreed - 114_183))
        XCTAssertFalse(aligned(.min, agreed))
    }

    // An amux creative's audio is a whole clock away from its video, so it still lands on the seam.
    func testAmuxStillSnapsWithTheVideoBoundaryKnown() {
        let tb = AVRational(num: 1, den: 90000)
        let shift = HLSSegmentProducer.seamDerivedAudioShift(
            audioBoundarySrcDts: ptsModulus, seamOutAudioTb: 15_675_000,
            videoBoundarySrcAudioTb: 0, timeBase: tb)
        XCTAssertEqual(audioOutput(srcDts: ptsModulus, shift: shift), 15_675_000)
    }
}
