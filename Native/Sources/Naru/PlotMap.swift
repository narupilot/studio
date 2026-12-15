import SwiftUI
import Foundation

/// Offline figure-eight route in normalized local coordinates.
private func routePoint(_ time: Double, duration: Double, comparison: Bool = false) -> CGPoint {
    let phase = 4 * Double.pi * time / max(duration, 1)
    let x = sin(phase)
    let y = sin(2 * phase)
    return CGPoint(x: 0.5 + 0.43 * x, y: 0.5 + 0.38 * y + (comparison ? 0.035 * cos(phase) : 0))
}

private func mapTime(_ seconds: Double) -> String {
    let s = max(0, Int(seconds.rounded()))
    return String(format: "%02d:%02d", s / 60, s % 60)
}

private struct MapSample: Sendable {
    let t: Double
    let point: CGPoint
}

/// Projects both recordings into the same local coordinate system.
private struct GPSProjection: Sendable {
    let primary: [MapSample]
    let comparison: [MapSample]
    let extent: CGSize
    let primaryGap: Double
    let comparisonGap: Double
    private static func gap(_ points: [MapSample]) -> Double {
        let deltas = zip(points, points.dropFirst()).map { $1.t - $0.t }.filter { $0 > 0 }.sorted()
        return max(2, (deltas.isEmpty ? 0 : deltas[deltas.count / 2]) * 5)
    }
    init(_ drive: DriveData) {
        let a = drive.gps.filter { $0.lat.isFinite && $0.lon.isFinite && $0.t.isFinite }
        let b = (drive.comparison?.gps ?? []).filter { $0.lat.isFinite && $0.lon.isFinite && $0.t.isFinite }
        let all = a + b
        guard let first = all.first else { primary = []; comparison = []; extent = .zero; primaryGap = 2; comparisonGap = 2; return }
        let cosLat = max(0.01, abs(cos(first.lat * .pi / 180)))
        let minX = all.map { $0.lon * cosLat }.min() ?? 0
        let maxX = all.map { $0.lon * cosLat }.max() ?? 1
        let minY = all.map { $0.lat }.min() ?? 0
        let maxY = all.map { $0.lat }.max() ?? 1
        let spanX = max(maxX - minX, 0.00000001), spanY = max(maxY - minY, 0.00000001)
        let scale = max(spanX, spanY)
        extent = CGSize(width: spanX / scale * 0.86, height: spanY / scale * 0.86)
        func convert(_ gps: [GPSPoint]) -> [MapSample] {
            // Keep a bounded number of points for drawing and hit testing.
            let strideBy = max(1, gps.count / 2500)
            return gps.enumerated().compactMap { i, p in
                guard i % strideBy == 0 || i == gps.count - 1 else { return nil }
                let x = 0.5 + (p.lon * cosLat - (minX + maxX) / 2) / scale * 0.86
                let y = 0.5 - (p.lat - (minY + maxY) / 2) / scale * 0.86
                return MapSample(t: p.t, point: CGPoint(x: x, y: y))
            }.sorted { $0.t < $1.t }
        }
        let pa = convert(a), pb = convert(b)
        primary = pa; comparison = pb
        primaryGap = Self.gap(pa); comparisonGap = Self.gap(pb)
    }
}

struct RouteMap: View {
    let clock: RouteClock
    @State private var candidates: [Double] = []
    @State private var choosing = false
    @State private var projection: GPSProjection?

    private func project(_ p: CGPoint, size: CGSize) -> CGPoint {
        if clock.drive != nil, let extent = projection?.extent {
            let scale = min(max(1, size.width - 24) / max(0.000001, extent.width),
                            max(1, size.height - 24) / max(0.000001, extent.height))
            return CGPoint(x: size.width / 2 + (p.x - 0.5) * scale,
                           y: size.height / 2 + (p.y - 0.5) * scale)
        }
        return CGPoint(x: 12 + p.x * max(1, size.width - 24), y: 12 + p.y * max(1, size.height - 24))
    }
    private func realPoint(at time: Double) -> CGPoint? {
        guard let points = projection?.primary, !points.isEmpty else { return nil }
        var low = 0, high = points.count
        while low < high {
            let mid = (low + high) / 2
            if points[mid].t < time { low = mid + 1 } else { high = mid }
        }
        if low == 0 { return time >= points[0].t - 0.5 ? points[0].point : nil }
        if low == points.count { return time <= points[points.count - 1].t + 0.5 ? points[points.count - 1].point : nil }
        let a = points[low - 1], b = points[low]
        guard b.t > a.t else { return a.point }
        if b.t - a.t > (projection?.primaryGap ?? 2) { return nil }
        let f = min(1, max(0, (time - a.t) / (b.t - a.t)))
        return CGPoint(x: a.point.x + (b.point.x - a.point.x) * f,
                       y: a.point.y + (b.point.y - a.point.y) * f)
    }
    private func routePath(_ size: CGSize, end: Double, comparison: Bool = false) -> Path {
        var path = Path()
        if clock.drive != nil {
            let points = comparison ? (projection?.comparison ?? []) : (projection?.primary ?? [])
            var previous: Double?
            let gap = comparison ? (projection?.comparisonGap ?? 2) : (projection?.primaryGap ?? 2)
            for p in points where p.t <= end {
                let point = project(p.point, size: size)
                if let previous, p.t - previous <= gap { path.addLine(to: point) }
                else { path.move(to: point) }
                previous = p.t
            }
            return path
        }
        let duration = max(1, clock.duration)
        let n = max(1, Int(800 * min(1, max(0, end / duration))))
        for i in 0...n {
            let t = min(end, duration) * Double(i) / Double(n)
            let p = project(routePoint(t, duration: duration, comparison: comparison), size: size)
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        return path
    }
    private func chooseTime(at point: CGPoint, size: CGSize) {
        if clock.drive != nil {
            let points = projection?.primary ?? []
            var groups: [[(Double, CGFloat)]] = []
            var active = false
            for p in points {
                let q = project(p.point, size: size)
                let distance = hypot(q.x - point.x, q.y - point.y)
                if distance < 15 {
                    if !active { groups.append([]) }
                    groups[groups.count - 1].append((p.t, distance)); active = true
                } else { active = false }
            }
            let nearest = groups.compactMap { $0.min(by: { $0.1 < $1.1 }) }.sorted { $0.0 < $1.0 }
            candidates = nearest.map { $0.0 }
            if candidates.count == 1 { clock.seek(candidates[0]) }
            else if candidates.count > 1 { choosing = true }
            return
        }
        let duration = max(1, clock.duration)
        let count = 1200
        var groups: [[(Double, CGFloat)]] = []
        var active = false
        for i in 0...count {
            let t = duration * Double(i) / Double(count)
            let p = project(routePoint(t, duration: duration), size: size)
            let distance = hypot(p.x - point.x, p.y - point.y)
            if distance < 15 {
                if !active { groups.append([]) }
                groups[groups.count - 1].append((t, distance))
                active = true
            } else { active = false }
        }
        let nearest = groups.compactMap { $0.min(by: { $0.1 < $1.1 }) }.sorted { $0.0 < $1.0 }
        candidates = nearest.map { $0.0 }
        if candidates.count == 1 { clock.seek(candidates[0]) }
        else if candidates.count > 1 { choosing = true }
    }
    private var mapCanvas: some View {
        GeometryReader { geo in
                Canvas { context, size in
                    let background = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 10)
                    context.fill(background, with: .color(Color(nsColor: .controlBackgroundColor)))
                    var grid = Path()
                    let spacing: CGFloat = 24
                    var x = spacing
                    while x < size.width {
                        grid.move(to: CGPoint(x: x, y: 0)); grid.addLine(to: CGPoint(x: x, y: size.height)); x += spacing
                    }
                    var y = spacing
                    while y < size.height {
                        grid.move(to: CGPoint(x: 0, y: y)); grid.addLine(to: CGPoint(x: size.width, y: y)); y += spacing
                    }
                    context.stroke(grid, with: .color(.secondary.opacity(0.10)), lineWidth: 1)
                    context.stroke(routePath(size, end: clock.duration), with: .color(.secondary.opacity(0.45)), style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                    if clock.comparison {
                        context.stroke(routePath(size, end: clock.duration, comparison: true), with: .color(.orange.opacity(0.8)), style: StrokeStyle(lineWidth: 2, dash: [4, 4]))
                    }
                    let a = max(0, clock.analysis.lowerBound)
                    let b = min(clock.duration, clock.analysis.upperBound)
                    if b > a {
                        var section = Path()
                        if clock.drive != nil {
                            var previous: Double?
                            for p in projection?.primary ?? [] where p.t >= a && p.t <= b {
                                let point = project(p.point, size: size)
                                if let previous, p.t - previous <= (projection?.primaryGap ?? 2) { section.addLine(to: point) }
                                else { section.move(to: point) }
                                previous = p.t
                            }
                        } else {
                            for i in 0...150 {
                                let t = a + (b - a) * Double(i) / 150
                                let p = project(routePoint(t, duration: clock.duration), size: size)
                                if i == 0 { section.move(to: p) } else { section.addLine(to: p) }
                            }
                        }
                        context.stroke(section, with: .color(.orange), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    }
                    context.stroke(routePath(size, end: clock.time), with: .color(.cyan), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                    let normalized = clock.drive != nil ? realPoint(at: clock.time) : routePoint(clock.time, duration: clock.duration)
                    guard let normalized else { return }
                    let current = project(normalized, size: size)
                    let marker = Path(ellipseIn: CGRect(x: current.x - 6, y: current.y - 6, width: 12, height: 12))
                    context.fill(marker, with: .color(.cyan))
                    context.stroke(marker, with: .color(.white), lineWidth: 2)
                }
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { value in chooseTime(at: value.location, size: geo.size) })
            }
    }

    private var compactMap: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text("주행 경로").font(.system(size: 11, weight: .semibold))
                Spacer(minLength: 0)
                Text(mapTime(clock.time)).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
            }
            mapCanvas.frame(minHeight: 30, maxHeight: .infinity)
            HStack(spacing: 4) {
                Circle().fill(.cyan).frame(width: 6, height: 6)
                Text("현재 위치")
                Circle().fill(.orange).frame(width: 6, height: 6)
                Text("분석 구간")
                Spacer(minLength: 0)
                Image(systemName: "location").help("오프라인 GPS")
            }.font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .help("경로를 클릭해 해당 시점으로 이동합니다.")
    }

    var body: some View {
        GeometryReader { geo in
            if geo.size.height < 250 || geo.size.width < 380 {
                compactMap
            } else {
                regularMap
            }
        }
        .task(id: clock.drive.map { ObjectIdentifier($0) }) {
            projection = nil
            guard let drive = clock.drive else { return }
            let work = Task.detached(priority: .userInitiated) { GPSProjection(drive) }
            let value = await work.value
            guard !Task.isCancelled else { return }
            projection = value
        }
        .confirmationDialog("이 위치의 시점 선택", isPresented: $choosing, titleVisibility: .visible) {
            ForEach(Array(candidates.enumerated()), id: \.offset) { _, t in
                Button(mapTime(t)) { clock.seek(t) }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("경로가 겹치는 위치입니다. 이동할 시점을 선택하세요.")
        }
    }

    private var regularMap: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("주행 경로").font(.headline)
                Spacer()
                Label("오프라인 GPS", systemImage: "location")
                    .font(.caption).foregroundStyle(.secondary)
            }
            mapCanvas.frame(minHeight: 125, idealHeight: 165)
            HStack {
                Circle().fill(.cyan).frame(width: 7, height: 7)
                Text("현재 위치").font(.caption)
                Circle().fill(.orange).frame(width: 7, height: 7)
                Text("분석 구간").font(.caption)
                Spacer()
                Text(mapTime(clock.time)).font(.caption.monospacedDigit())
            }.foregroundStyle(.secondary)
            Text("경로를 클릭해 해당 시점으로 이동합니다.")
                .font(.caption).foregroundStyle(.secondary)
        }

    }
}
