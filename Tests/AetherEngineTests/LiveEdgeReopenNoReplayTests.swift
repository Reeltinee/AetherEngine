import Testing
import Foundation
import Darwin
@testable import AetherEngine

/// A live session at the edge whose ingest reopens (a stalled or dropped source) must not hand the
/// viewer segments it already delivered. The edge join's coverage reaches several seconds back from the
/// newest segment, so a reopen that joined "at the edge" re-read 5 to 8 one-second segments the old
/// reader had delivered, and on a provider that paused every few seconds that was a backward jump every
/// few seconds. The stall rule that started those reopens counted playlist polls only, which on 1 s
/// segments is 7 s.
@Suite("Live edge reopen without replay", .offCooperativePool, .timeLimit(.minutes(3)))
struct LiveEdgeReopenNoReplayTests {

    private func playlist(sequence: Int, count: Int, duration: Double = 1) -> HLSMediaPlaylist {
        HLSMediaPlaylist(
            targetDuration: duration,
            mediaSequence: sequence,
            segments: (0..<count).map {
                HLSMediaSegment(uri: "seg\(sequence + $0).ts", duration: duration, discontinuityBefore: false)
            },
            hasEndList: false,
            isEncrypted: false,
            hasUnsupportedEncryption: false,
            hasMap: false
        )
    }

    // MARK: - Tracker

    @Test("an edge join after a floor starts at the floor when the edge's coverage reaches behind it")
    func floorWinsOverCoverage() {
        // The plain edge join of this listing starts at seg52 (8 segments).
        var tracker = HLSPlaylistTracker(joinPoint: .liveEdgeAfter(57))
        let batch = tracker.newSegments(in: playlist(sequence: 0, count: 60))
        #expect(batch.map(\.uri) == ["seg57.ts", "seg58.ts", "seg59.ts"])
        #expect(batch.first?.discontinuityBefore == false)
        #expect(tracker.lastBatchFirstSequence == 57)
        #expect(tracker.lastBatchRejoinedAtEdge == false)

        let next = tracker.newSegments(in: playlist(sequence: 0, count: 61))
        #expect(next.map(\.uri) == ["seg60.ts"])
    }

    @Test("an edge join after a floor the edge has moved past is a plain edge join")
    func edgeWinsOverAnOldFloor() {
        var tracker = HLSPlaylistTracker(joinPoint: .liveEdgeAfter(10))
        let batch = tracker.newSegments(in: playlist(sequence: 0, count: 60))
        #expect(batch.first?.uri == "seg52.ts")
        #expect(batch.count == 8)
    }

    @Test("an edge join after a floor not listed yet waits for it, then continues from it")
    func waitsForAnUnlistedFloor() {
        var tracker = HLSPlaylistTracker(joinPoint: .liveEdgeAfter(60))
        #expect(tracker.newSegments(in: playlist(sequence: 0, count: 60)).isEmpty)
        #expect(tracker.newSegments(in: playlist(sequence: 0, count: 60)).isEmpty)
        let next = tracker.newSegments(in: playlist(sequence: 2, count: 60))
        #expect(next.map(\.uri) == ["seg60.ts", "seg61.ts"])
    }

    @Test("only joins behind the edge count as behind it")
    func joinsAtEdge() {
        #expect(HLSPlaylistTracker.JoinPoint.liveEdge.joinsAtEdge)
        #expect(HLSPlaylistTracker.JoinPoint.liveEdgeAfter(3).joinsAtEdge)
        #expect(!HLSPlaylistTracker.JoinPoint.playlistStart.joinsAtEdge)
        #expect(!HLSPlaylistTracker.JoinPoint.sequence(3).joinsAtEdge)
    }

    // MARK: - Reader

    @Test("the shipped stall rule needs time as well as polls")
    func stallRuleHasAClock() {
        let shipped = HLSLiveIngestReader.Deadlines.shipped
        #expect(shipped.stalledRefreshes == 6)
        #expect(shipped.stalledSeconds >= 20)
    }

    @Test("a 1 s-segment playlist that pauses for 9 s does not end the ingest")
    func pauseIsNotAStall() async throws {
        let origin = try #require(GrowingOrigin(segment: makeSegment))
        defer { origin.stop() }
        origin.publish(upTo: 12)
        let url = try #require(URL(string: "http://127.0.0.1:\(origin.port)/media.m3u8"))
        let reader = HLSLiveIngestReader(playlistURL: url)
        defer { reader.close() }
        let drain = Drain(reader)
        try await waitFor { drain.data.count >= 8 * segmentBytes }

        // A bursty provider's pause: nothing new for 9 s (nine 1 s polls), then a burst.
        try await Task.sleep(nanoseconds: 9_000_000_000)
        #expect(reader.terminalError == nil)
        origin.publish(upTo: 20)
        try await waitFor { origin.highestRequested >= 19 }
        #expect(reader.terminalError == nil)
        #expect(origin.requestedTwice.isEmpty, "re-fetched \(origin.requestedTwice)")
    }

    @Test("a reopen at the edge never goes back before the last delivered segment, on every reopen")
    func reopensResumeAfterDelivery() async throws {
        let origin = try #require(GrowingOrigin(segment: makeSegment))
        defer { origin.stop() }
        origin.publish(upTo: 20)
        let url = try #require(URL(string: "http://127.0.0.1:\(origin.port)/media.m3u8"))
        let first = HLSLiveIngestReader(playlistURL: url)
        defer { first.close() }

        // Nothing delivered yet: the reopen is a plain edge join.
        #expect(first.makeFreshMainReader()?.joinPoint == .liveEdge)

        let drain = Drain(first)
        try await waitFor { origin.highestRequested >= 20 && drain.data.count >= 8 * segmentBytes }
        // The listing is seg0...seg20; the first reader joined 13...20 and delivered them all.
        let firstResume = try #require(resumeSequence(first.makeFreshMainReader()))
        #expect(firstResume == 21)
        first.close()

        // The engine's factory holds the first reader. A second reopen after the reader that replaced
        // it delivered more must resume after THAT reader, not go back to where the first one stopped.
        let second = try #require(first.makeFreshMainReader())
        #expect(second.joinPoint == .liveEdgeAfter(21))
        let secondDrain = Drain(second)
        defer { second.close() }
        origin.publish(upTo: 26)
        try await waitFor { secondDrain.data.count >= 6 * segmentBytes }
        #expect(origin.requests(for: 13...20).allSatisfy { $0 == 1 }, "the reopen re-read delivered segments")
        let secondDelivered = secondDrain.data
        #expect(secondDelivered.prefix(segmentBytes) == makeSegment(21))

        let third = try #require(first.makeFreshMainReader())
        // The second reader delivered 21...26.
        #expect(third.joinPoint == .liveEdgeAfter(27))
        third.close()
    }

    @Test("a reopen whose reader never delivered keeps the floor it was given")
    func failedReopenKeepsTheFloor() {
        let url = URL(string: "http://127.0.0.1:9/media.m3u8")!
        let reader = HLSLiveIngestReader(playlistURL: url)
        defer { reader.close() }
        reader.setJoinPoint(.liveEdgeAfter(41))
        let fresh = reader.makeFreshMainReader()
        defer { fresh?.close() }
        #expect(fresh?.joinPoint == .liveEdgeAfter(41))
    }

    @Test("ending a tune releases the last reopened reader even when it never delivered")
    func releasesReopenedReader() throws {
        weak var last: HLSLiveIngestReader?
        do {
            let url = try #require(URL(string: "https://origin.example/media.m3u8"))
            let first = HLSLiveIngestReader(playlistURL: url)
            let next = try #require(first.makeFreshMainReader())
            last = next
            next.close()
            first.invalidateTransport()
        }
        #expect(last == nil)
    }

    // MARK: - Measurement

    /// Prints what stays after tunes with reopens end: readers alive and this process's memory.
    @Test("what a reopened tune leaves behind")
    func retentionMeasurement() async throws {
        try await tuneAndCount(label: "warmup", tunes: 5, reopens: 3)
        for (tunes, reopens) in [(1, 1), (1, 10), (1, 50), (30, 1), (30, 0)] {
            try await tuneAndCount(label: "run", tunes: tunes, reopens: reopens)
        }
    }

    private final class WeakReader { weak var reader: HLSLiveIngestReader?; init(_ r: HLSLiveIngestReader) { reader = r } }

    private func footprintKB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint / 1024) : -1
    }

    private func heapKB() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return Int(stats.size_in_use / 1024)
    }

    private func tuneAndCount(label: String, tunes: Int, reopens: Int) async throws {
        let segmentSize = 512 * 1024
        let heapBefore = heapKB(), footBefore = footprintKB()
        var seen: [WeakReader] = []
        for _ in 0..<tunes {
            let origin = try #require(GrowingOrigin(segment: { _ in Data(repeating: 0x47, count: segmentSize) }))
            origin.publish(upTo: 20)
            let url = try #require(URL(string: "http://127.0.0.1:\(origin.port)/media.m3u8"))
            let first = HLSLiveIngestReader(playlistURL: url)
            seen.append(WeakReader(first))
            var reader = first
            for turn in 0...reopens {
                let current = reader
                let counter = CountingDrain(current)
                defer { current.close() }
                try await waitFor(timeout: 10) { counter.bytes >= segmentSize }
                reader.close()
                // Its thread holds the reader until its last read returns.
                try await waitFor(timeout: 10) { counter.finished }
                if turn < reopens {
                    origin.publish(upTo: 23 + 3 * turn)
                    reader = try #require(first.makeFreshMainReader())
                    seen.append(WeakReader(reader))
                }
            }
            first.invalidateTransport()
            origin.stop()
        }
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let alive = seen.filter { $0.reader != nil }.count
        print("RETAINED \(label) tunes=\(tunes) reopens=\(reopens) alive=\(alive) of \(seen.count) "
              + "heapKB=\(heapKB() - heapBefore) footprintKB=\(footprintKB() - footBefore)")
    }

    /// Reads and counts without keeping the bytes.
    private final class CountingDrain: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var done = false
        var bytes: Int { lock.withLock { count } }
        var finished: Bool { lock.withLock { done } }

        init(_ reader: HLSLiveIngestReader) {
            Thread.detachNewThread { [self] in
                var buf = [UInt8](repeating: 0, count: 32 * 1024)
                while true {
                    let n = buf.withUnsafeMutableBufferPointer { reader.read($0.baseAddress, size: Int32($0.count)) }
                    if n <= 0 { break }
                    lock.withLock { count += Int(n) }
                }
                lock.withLock { done = true }
            }
        }
    }

    // MARK: - Support

    private func resumeSequence(_ reader: HLSLiveIngestReader?) -> Int? {
        defer { reader?.close() }
        guard case .liveEdgeAfter(let floor)? = reader?.joinPoint else { return nil }
        return floor
    }

    private let segmentBytes = 4 * 188

    private func makeSegment(_ index: Int) -> Data {
        var data = Data(capacity: 4 * 188)
        for packet in 0..<4 {
            var ts = [UInt8](repeating: UInt8(truncatingIfNeeded: index), count: 188)
            ts[0] = 0x47
            ts[1] = UInt8(truncatingIfNeeded: packet)
            data.append(contentsOf: ts)
        }
        return data
    }

    private func waitFor(timeout: TimeInterval = 30, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { throw CancellationError() }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// Reads the reader on its own thread until it is closed.
    private final class Drain: @unchecked Sendable {
        private let lock = NSLock()
        private var _data = Data()
        var data: Data { lock.withLock { _data } }

        init(_ reader: HLSLiveIngestReader) {
            Thread.detachNewThread { [self] in
                var buf = [UInt8](repeating: 0, count: 32 * 1024)
                while true {
                    let n = buf.withUnsafeMutableBufferPointer { reader.read($0.baseAddress, size: Int32($0.count)) }
                    if n <= 0 { break }
                    lock.withLock { _data.append(contentsOf: buf[0..<Int(n)]) }
                }
            }
        }
    }

    /// A live origin of 1 s segments that lists `0...newest` (at most the last 60) and counts each
    /// segment request.
    private final class GrowingOrigin: @unchecked Sendable {
        let port: UInt16
        private let listener: LoopbackListener
        private let segment: (Int) -> Data
        private let lock = NSLock()
        private var newest = -1
        private var counts: [Int: Int] = [:]

        var highestRequested: Int { lock.withLock { counts.keys.max() ?? -1 } }
        var requestedTwice: [Int] { lock.withLock { counts.filter { $0.value > 1 }.map(\.key).sorted() } }
        func requests(for range: ClosedRange<Int>) -> [Int] { lock.withLock { range.map { counts[$0] ?? 0 } } }
        func publish(upTo index: Int) { lock.withLock { newest = index } }

        init?(segment: @escaping (Int) -> Data) {
            self.segment = segment
            guard let listener = LoopbackListener(backlog: 16) else { return nil }
            self.listener = listener
            port = listener.port
            listener.start { [weak self] conn in
                guard let self else { close(conn); return false }
                Thread.detachNewThread { [weak self] in self?.serve(conn) }
                return true
            }
        }

        func stop() { listener.stop() }

        private func playlist() -> Data {
            let last = lock.withLock { newest }
            let first = max(0, last - 59)
            var lines = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:1", "#EXT-X-MEDIA-SEQUENCE:\(first)"]
            if last >= first {
                for index in first...last {
                    lines.append("#EXTINF:1.0,")
                    lines.append("seg\(index).ts")
                }
            }
            return Data(lines.joined(separator: "\n").utf8)
        }

        private func serve(_ conn: Int32) {
            defer { close(conn) }
            var request = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while request.range(of: Data("\r\n\r\n".utf8)) == nil {
                let n = read(conn, &buf, buf.count)
                guard n > 0 else { return }
                request.append(contentsOf: buf[0..<n])
                if request.count > 64 * 1024 { return }
            }
            guard let head = String(data: request, encoding: .utf8),
                  let path = head.components(separatedBy: "\r\n").first?.components(separatedBy: " ").dropFirst().first
            else { return }
            let body: Data
            if path.hasSuffix("media.m3u8") {
                body = playlist()
            } else if let name = path.components(separatedBy: "/").last, name.hasPrefix("seg"), name.hasSuffix(".ts"),
                      let index = Int(name.dropFirst(3).dropLast(3)), index >= 0,
                      index <= lock.withLock({ newest }) {
                lock.withLock { counts[index, default: 0] += 1 }
                body = segment(index)
            } else {
                let notFound = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = notFound.withCString { write(conn, $0, strlen($0)) }
                return
            }
            let header = "HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            _ = header.withCString { write(conn, $0, strlen($0)) }
            body.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var sent = 0
                while sent < raw.count {
                    let n = write(conn, base + sent, raw.count - sent)
                    if n <= 0 { return }
                    sent += n
                }
            }
        }
    }
}
