import Foundation

/// Reuse capture times already visited by the graph or playback reader. A
/// camera can resolve a paused scrub into another segment before its signal
/// columns are ready. A miss never triggers a speculative full-route scan.
/// No signal arrays, compressed bytes, or extra decoder pools are retained.
final class CameraWindows: @unchecked Sendable {
    private struct Entry {
        let segment: Int
        let interval: ClosedRange<Double>
        let media: DriveMedia
    }
    private let lock = NSLock()
    private var entries: [Entry] = []
    private var cost = 0
    private let limit: Int
    init(limit: Int = 96_000) { self.limit = limit }

    func lookup(_ t: Double) -> DriveMedia? {
        lock.withLock {
            guard let i = entries.firstIndex(where: { $0.interval.contains(t) }) else { return nil }
            if i > 0 { entries.insert(entries.remove(at: i), at: 0) }
            return entries.first?.media
        }
    }

    func record(_ slice: SegmentSlice, media: DriveMedia) {
        guard slice.complete, !slice.captures.isEmpty, slice.info["incompleteSegments"] == "[]",
              media.stampCount > 0, media.stampCount <= limit, slice.end >= slice.start else { return }
        let entry = Entry(segment: slice.id, interval: slice.start...slice.end, media: media)
        lock.withLock {
            if let i = entries.firstIndex(where: { $0.segment == slice.id }) {
                cost -= entries.remove(at: i).media.stampCount
            }
            entries.insert(entry, at: 0)
            cost += media.stampCount
            while cost > limit || entries.count > 96 {
                cost -= entries.removeLast().media.stampCount
            }
        }
    }

    /// Optional work on the overview reader's queue, only after pulling the
    /// same messages for a visible graph, track or map. Ignore unverified clocks.
    func observe(_ slice: SegmentSlice, files: [SourceFile], sharing: DriveMedia) {
        guard !slice.captures.isEmpty, !Task.isCancelled,
              !lock.withLock({ entries.contains(where: { $0.segment == slice.id }) }) else { return }
        let frames = slice.captures.compactMap { value -> FrameStamp? in
            guard value.sof > 0, value.segment == slice.id else { return nil }
            return value.stamp(origin: slice.origin)
        }
        guard !frames.isEmpty, let media = try? DriveMedia(files: files, frames: frames,
            sharing: sharing, allowEstimates: false), !Task.isCancelled else { return }
        record(slice, media: media)
    }
}
