// Tests/AetherEngineTests/LiveDiscontinuityTests.swift
// Pins the producer-flag -> provider -> playlist-builder path for #EXT-X-DISCONTINUITY placement.
// Does not use the mpegts demuxer (it normalizes PTS jumps before the producer sees them).
import XCTest
import AetherLibavutil
@testable import AetherEngine

/// Hand-built segment list with a discontinuity at a known index; only playlist-builder-relevant members are meaningful.
private final class MockLiveProvider: HLSSegmentProvider, @unchecked Sendable {
    let count: Int
    let discontinuousIndex: Int

    init(count: Int, discontinuousIndex: Int) {
        self.count = count
        self.discontinuousIndex = discontinuousIndex
    }

    func initSegment() -> Data? { Data([0x00]) }
    func mediaSegment(at index: Int) -> Data? { Data([0x00]) }
    var segmentCount: Int { count }
    func segmentDuration(at index: Int) -> Double { 5.0 }
    func segmentIsDiscontinuous(at index: Int) -> Bool { index == discontinuousIndex }
    var playlistType: HLSPlaylistType { .live }
    // No window sliding (firstVisible=0): every segment listed, tag position unambiguous.
    func notePlaylistBuild() -> (visibleCount: Int, refreshCounter: Int, endlistAdded: Bool) {
        (visibleCount: count, refreshCounter: 1, endlistAdded: false)
    }
}

final class LiveDiscontinuityTests: XCTestCase {

    /// A step back the monotonic gate does not repair is rebased: nothing between the two reaches the muxer
    /// backward (a 1 s step back once did, at a 1.5 s threshold).
    func testEveryBackwardStepIsRepairedOrRebased() {
        for rate in [1_000, 44_100, 48_000, 90_000] {
            let ceiling = Int64(HLSSegmentProducer.monotonicGlitchCeilingSeconds * Double(rate))
            XCTAssertTrue(HLSSegmentProducer.isTimelineDiscontinuity(
                jumpTicks: -ceiling - 1, tickSeconds: 1 / Double(rate)))
        }
    }

    func testAStepOfExactlyTheCeilingIsTheMonotonicGates() {
        let tick = 1.0 / 90_000
        XCTAssertFalse(HLSSegmentProducer.isTimelineDiscontinuity(jumpTicks: -45_000, tickSeconds: tick))
        XCTAssertTrue(HLSSegmentProducer.isTimelineDiscontinuity(jumpTicks: -45_001, tickSeconds: tick))
        XCTAssertTrue(HLSSegmentProducer.isTimelineDiscontinuity(jumpTicks: -90_000, tickSeconds: tick))
        XCTAssertFalse(HLSSegmentProducer.isTimelineDiscontinuity(jumpTicks: 899_999, tickSeconds: tick))
        XCTAssertTrue(HLSSegmentProducer.isTimelineDiscontinuity(jumpTicks: 900_000, tickSeconds: tick))
        XCTAssertFalse(HLSSegmentProducer.isTimelineDiscontinuity(jumpTicks: -900_000, tickSeconds: 0))
    }

    func testOverlapOnAudioStreamChangeEndsAtTheReplayThreshold() {
        func overlaps(_ early: Int64) -> Bool {
            HLSSegmentProducer.isBridgedOverlap(earlyTicks: early, durationTicks: 1_024, tickSeconds: 1.0 / 48_000)
        }
        XCTAssertFalse(overlaps(-48_000))
        XCTAssertFalse(overlaps(512))
        XCTAssertTrue(overlaps(513))
        XCTAssertTrue(overlaps(48_000))
        XCTAssertFalse(overlaps(72_000))
    }

    /// A short step back rebases but leaves the replay guard the history the other track may need.
    func testAShortStepBackKeepsTheReplayHistory() {
        let tick = 1.0 / 90_000
        XCTAssertFalse(HLSSegmentProducer.seamResetsReplayHistory(jumpTicks: -117_000, tickSeconds: tick))
        XCTAssertTrue(HLSSegmentProducer.seamResetsReplayHistory(jumpTicks: -135_000, tickSeconds: tick))
        XCTAssertTrue(HLSSegmentProducer.seamResetsReplayHistory(jumpTicks: 1_080_000, tickSeconds: tick))
    }

    /// After a seam, silence starts no earlier than the segment's picture, and none goes in before it is known.
    func testFillAfterASeamWaitsForThePicture() {
        let video = AVRational(num: 1, den: 90_000), audio = AVRational(num: 1, den: 48_000)
        XCTAssertNil(HLSSegmentProducer.fillStartAfterSeam(866_304, segmentVideoStartPts: Int64.min,
                                                           videoTimeBase: video, audioTimeBase: audio))
        XCTAssertEqual(HLSSegmentProducer.fillStartAfterSeam(866_304, segmentVideoStartPts: 1_801_800,
                                                             videoTimeBase: video, audioTimeBase: audio), 960_960)
        XCTAssertEqual(HLSSegmentProducer.fillStartAfterSeam(970_000, segmentVideoStartPts: 1_801_800,
                                                             videoTimeBase: video, audioTimeBase: audio), 970_000)
    }

    func testDiscontinuityTagPrecedesOnlyTheBoundarySegment() {
        let provider = MockLiveProvider(count: 5, discontinuousIndex: 2)
        let playlist = HLSLocalServer.buildMediaPlaylistText(provider: provider)
        let lines = playlist.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        // Exactly one discontinuity tag.
        let tagCount = lines.filter { $0 == "#EXT-X-DISCONTINUITY" }.count
        XCTAssertEqual(tagCount, 1, "expected exactly one #EXT-X-DISCONTINUITY tag")

        // The tag must immediately precede seg2's #EXTINF, and seg2's URI
        // must follow that #EXTINF.
        guard let tagIdx = lines.firstIndex(of: "#EXT-X-DISCONTINUITY") else {
            return XCTFail("no #EXT-X-DISCONTINUITY tag emitted")
        }
        XCTAssertTrue(lines[tagIdx + 1].hasPrefix("#EXTINF:"),
                      "tag must be immediately followed by an #EXTINF")
        XCTAssertEqual(lines[tagIdx + 2], "seg2.mp4",
                       "the tagged segment must be seg2 (the discontinuous index)")

        // Verify no other segment carries the tag (seg0/1/3/4).
        for i in [0, 1, 3, 4] {
            guard let uriIdx = lines.firstIndex(of: "seg\(i).mp4") else {
                return XCTFail("seg\(i).mp4 missing from playlist")
            }
            // URI is preceded by #EXTINF, which is preceded by MAP (seg0) or prior URI, never a discontinuity tag.
            XCTAssertNotEqual(lines[uriIdx - 2], "#EXT-X-DISCONTINUITY",
                              "seg\(i) must not be flagged discontinuous")
        }
    }

    func testNoTagWhenNoDiscontinuity() {
        // discontinuousIndex out of range: no segment flagged.
        let provider = MockLiveProvider(count: 4, discontinuousIndex: -1)
        let playlist = HLSLocalServer.buildMediaPlaylistText(provider: provider)
        // Use exact-line match: #EXT-X-DISCONTINUITY-SEQUENCE header (RFC 8216 6.2.2) would fool a substring check.
        let lines = playlist.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        XCTAssertFalse(lines.contains("#EXT-X-DISCONTINUITY"),
                       "a playlist with no discontinuous segment must not emit the tag")
        XCTAssertTrue(playlist.contains("#EXT-X-DISCONTINUITY-SEQUENCE:0"),
                      "live playlists must carry the discontinuity-sequence header")
    }

    func testFirstSegmentDiscontinuityIsEmittedAfterMap() {
        // seg0 discontinuity is legal; tag must still appear after #EXT-X-MAP.
        let provider = MockLiveProvider(count: 3, discontinuousIndex: 0)
        let playlist = HLSLocalServer.buildMediaPlaylistText(provider: provider)
        let lines = playlist.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        guard let tagIdx = lines.firstIndex(of: "#EXT-X-DISCONTINUITY") else {
            return XCTFail("no tag emitted for a seg0 discontinuity")
        }
        XCTAssertTrue(lines[tagIdx + 1].hasPrefix("#EXTINF:"))
        XCTAssertEqual(lines[tagIdx + 2], "seg0.mp4")
    }
}
