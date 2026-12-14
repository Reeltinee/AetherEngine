import Foundation

/// A copy of what the loopback server hands the native player, for harnesses that judge the
/// served bytes (picture against sound, timestamps across a seam) instead of the log. Off unless
/// the process environment names a directory in `AETHER_SERVED_DUMP`; a shipping host never sets
/// it. Each server instance writes into its own subdirectory: every init version it served, every
/// segment it delivered (`seg<N>.mp4`), the last media playlist, and `segments.tsv` with one line
/// per delivered segment (index, init version, discontinuity flag, duration).
final class ServedMediaDump: @unchecked Sendable {
    static let directory: URL? = {
        guard let path = ProcessInfo.processInfo.environment["AETHER_SERVED_DUMP"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }()

    private static let counterLock = NSLock()
    nonisolated(unsafe) private static var counter = 0

    private let dir: URL
    private let lock = NSLock()
    private var seenInits = Set<Int>()

    /// Nil when dumping is off.
    static func make() -> ServedMediaDump? {
        guard let base = directory else { return nil }
        let n: Int = counterLock.withLock { counter += 1; return counter }
        let dir = base.appendingPathComponent(String(format: "server-%03d", n), isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        return ServedMediaDump(dir: dir)
    }

    private init(dir: URL) { self.dir = dir }

    func initSegment(version: Int, data: Data) {
        let first: Bool = lock.withLock { seenInits.insert(version).inserted }
        guard first else { return }
        try? data.write(to: dir.appendingPathComponent("init\(version).mp4"), options: .atomic)
    }

    func mediaPlaylist(_ body: String) {
        try? Data(body.utf8).write(to: dir.appendingPathComponent("media.m3u8"), options: .atomic)
    }

    func segment(index: Int, provider: HLSSegmentProvider?) {
        guard let provider else { return }
        let target = dir.appendingPathComponent("seg\(index).mp4")
        if let url = provider.mediaSegmentURL(at: index) {
            try? FileManager.default.removeItem(at: target)
            try? FileManager.default.copyItem(at: url, to: target)
        } else if let data = provider.mediaSegment(at: index) {
            try? data.write(to: target, options: .atomic)
        } else {
            return
        }
        let version = provider.initVersionID(forSegment: index)
        if let data = provider.initSegment(versionID: version) {
            initSegment(version: version, data: data)
        }
        let line = String(format: "%d\t%d\t%d\t%.6f\n", index, version,
                          provider.segmentIsDiscontinuous(at: index) ? 1 : 0,
                          provider.segmentDuration(at: index))
        lock.withLock {
            let log = dir.appendingPathComponent("segments.tsv")
            if let handle = try? FileHandle(forWritingTo: log) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            } else {
                try? Data(line.utf8).write(to: log)
            }
        }
    }
}
