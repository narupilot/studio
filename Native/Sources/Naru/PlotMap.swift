import SwiftUI
import Foundation

struct MapSample: Sendable {
    let t: Double
    let point: CGPoint
    let breakBefore: Bool
}

/// Both recordings share a local, aspect-preserving projection.
struct GPSProjection: Sendable {
    let primary: [MapSample]
    let comparison: [MapSample]
    let route: Path
    let otherRoute: Path
    let extent: CGSize
    private static func path(_ points: [MapSample]) -> Path {
        var path = Path(), started = false
        for p in points {
            if started && !p.breakBefore { path.addLine(to: p.point) }
            else { path.move(to: p.point) }
            started = true
        }
        return path
    }
    init(_ drive: DriveData, other:DriveData?=nil) {
        self.init(primary: drive.gps, comparison: (other ?? drive.comparison)?.gps ?? [])
    }
    init(primary positions: [GPSPoint], comparison other: [GPSPoint] = []) {
        func valid(_ p: GPSPoint) -> Bool {
            p.t.isFinite && (-90...90).contains(p.lat) && (-180...180).contains(p.lon)
        }
        let a = positions.filter(valid)
        let b = other.filter(valid)
        let all = a + b
        guard let first = all.first else {
            primary = []; comparison = []; route = Path(); otherRoute = Path(); extent = .zero
            return
        }
        let cosLat = max(0.01, abs(cos(first.lat * .pi / 180)))
        var minX = Double.infinity, maxX = -Double.infinity
        var minY = Double.infinity, maxY = -Double.infinity
        for p in all {
            minX = min(minX, p.lon * cosLat); maxX = max(maxX, p.lon * cosLat)
            minY = min(minY, p.lat); maxY = max(maxY, p.lat)
        }
        let spanX = max(maxX - minX, 0.00000001), spanY = max(maxY - minY, 0.00000001)
        let scale = max(spanX, spanY)
        extent = CGSize(width: spanX / scale * 0.86, height: spanY / scale * 0.86)
        func convert(_ gps: [GPSPoint]) -> [MapSample] {
            let sorted = gps.sorted { $0.t < $1.t }
            let deltas = zip(sorted, sorted.dropFirst()).map { $1.t - $0.t }.filter { $0 > 0 }.sorted()
            // A few isolated fixes do not establish a sampling interval.
            let maxGap = deltas.count < 3 ? 2 : min(5, max(2, deltas[deltas.count / 2] * 5))
            let strideBy = max(1, (sorted.count + 2499) / 2500)
            var result: [MapSample] = [], disconnected = false
            for (i, p) in sorted.enumerated() {
                if i % 4096 == 0 && Task.isCancelled { return [] }
                if i > 0 && p.t - sorted[i - 1].t > maxGap { disconnected = true }
                guard i % strideBy == 0 || i == sorted.count - 1 else { continue }
                result.append(MapSample(t: p.t, point: CGPoint(
                    x: 0.5 + (p.lon * cosLat - (minX + maxX) / 2) / scale * 0.86,
                    y: 0.5 - (p.lat - (minY + maxY) / 2) / scale * 0.86), breakBefore: disconnected))
                disconnected = false
            }
            return result
        }
        let pa = convert(a), pb = convert(b)
        primary = pa; comparison = pb
        route = Self.path(pa); otherRoute = Self.path(pb)
    }
    // Clip only visible strokes. These endpoints are for display, never samples.
    // A progressively growing extent changes every projected coordinate, even
    // with the same route identity and analysis range. Derive the highlight
    // from this exact snapshot, never a task cached by range alone.
    func section(_ range: ClosedRange<Double>) -> Path {
        guard let first = primary.first, let last = primary.last else { return Path() }
        if range.lowerBound <= first.t && range.upperBound >= last.t { return route }
        var result = Path(), connected = false
        for (a, b) in zip(primary, primary.dropFirst()) {
            if a.t >= range.upperBound { break }
            guard b.t > range.lowerBound, b.t > a.t, !b.breakBefore else {
                connected = false
                continue
            }
            func position(_ time: Double) -> CGPoint {
                if time <= a.t { return a.point }
                if time >= b.t { return b.point }
                let f = (time - a.t) / (b.t - a.t)
                return CGPoint(x: a.point.x + f * (b.point.x - a.point.x),
                               y: a.point.y + f * (b.point.y - a.point.y))
            }
            if !connected { result.move(to: position(range.lowerBound)) }
            result.addLine(to: position(range.upperBound))
            connected = true
        }
        return result
    }
    func point(at time: Double) -> CGPoint? {
        guard !primary.isEmpty else { return nil }
        var lo = 0, hi = primary.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if primary[mid].t < time { lo = mid + 1 } else { hi = mid }
        }
        if lo == 0 { return abs(time - primary[0].t) <= 0.5 ? primary[0].point : nil }
        if lo == primary.count { return abs(time - primary[lo - 1].t) <= 0.5 ? primary[lo - 1].point : nil }
        let a = primary[lo - 1], b = primary[lo]
        if abs(time - b.t) < 0.000001 { return b.point }
        guard !b.breakBefore else { return nil }
        guard b.t > a.t else { return a.point }
        let f = (time - a.t) / (b.t - a.t)
        return CGPoint(x: a.point.x + (b.point.x - a.point.x) * f, y: a.point.y + (b.point.y - a.point.y) * f)
    }
    func transform(_ size: CGSize) -> CGAffineTransform {
        let scale = min(max(1, size.width - 24) / max(0.000001, extent.width),
                        max(1, size.height - 24) / max(0.000001, extent.height))
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
            tx: size.width / 2 - scale / 2, ty: size.height / 2 - scale / 2)
    }
    func candidates(at location: CGPoint, size: CGSize) -> [Double] {
        let transform = transform(size)
        var result: [Double] = []
        var best: (time: Double, distance: CGFloat)?
        func finish() {
            if let best { result.append(best.time) }
            best = nil
        }
        for i in primary.indices {
            let p = primary[i]
            let end = p.point.applying(transform)
            let start: CGPoint
            let startTime: Double
            if i > 0 && !p.breakBefore {
                start = primary[i - 1].point.applying(transform)
                startTime = primary[i - 1].t
            } else {
                finish(); start = end; startTime = p.t
            }
            let dx = end.x - start.x, dy = end.y - start.y
            let length2 = dx * dx + dy * dy
            let f = length2 > 0 ? min(1, max(0, ((location.x - start.x) * dx + (location.y - start.y) * dy) / length2)) : 0
            let d = hypot(location.x - start.x - f * dx, location.y - start.y - f * dy)
            if d < 15 {
                if best == nil || d < best!.distance {
                    best = (startTime + Double(f) * (p.t - startTime), d)
                }
            } else { finish() }
        }
        finish()
        return result.sorted()
    }
}

private struct MapDrawing: View {
    let projection: GPSProjection
    let analysis: ClosedRange<Double>
    let comparison: Bool
    var body: some View {
        let section = projection.section(analysis)
        Canvas { context, size in
            let bg = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 8)
            context.fill(bg, with: .color(Color(nsColor: .controlBackgroundColor)))
            let transform = projection.transform(size)
            context.stroke(projection.route.applying(transform), with: .color(.secondary.opacity(0.6)),
                           style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
            if comparison {
                context.stroke(projection.otherRoute.applying(transform), with: .color(.orange.opacity(0.8)),
                               style: StrokeStyle(lineWidth: 2, dash: [4, 4]))
            }
            if !section.isEmpty {
                context.stroke(section.applying(transform), with: .color(.accentColor),
                               style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
            }
        }
    }
}

private struct MapMarker: View {
    let clock: RouteClock
    let projection: GPSProjection
    var body: some View {
        let point = projection.point(at: clock.time)
        Canvas { context, size in
            guard let point else { return }
            let p = point.applying(projection.transform(size))
            let marker = Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10))
            context.fill(marker, with: .color(.cyan))
            context.stroke(marker, with: .color(.white), lineWidth: 2)
        }.allowsHitTesting(false)
    }
}

private struct MapTime: View {
    let clock: RouteClock
    var body: some View {
        Text(RouteClock.timestamp(clock.time)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
    }
}

struct RouteMap: View {
    let clock: RouteClock
    @State private var projection: GPSProjection?
    @State private var projectedDrive: ObjectIdentifier?
    @State private var candidates: [Double] = []
    @State private var choosing = false
    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.height < 250 || geo.size.width < 380
            VStack(alignment: .leading, spacing: compact ? 3 : 8) {
                HStack {
                    Text("주행 경로").font(compact ? .system(size: 11, weight: .semibold) : .headline)
                    if clock.overview.busy {
                        ProgressView().controlSize(.mini).accessibilityLabel("주행 경로 읽는 중")
                    }
                    if let message = clock.overview.problem {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help(message)
                    }
                    Spacer()
                    MapTime(clock: clock)
                }
                GeometryReader { mapGeo in
                    if let projection,projectedDrive == clock.displayData.map({ObjectIdentifier($0.plan)}), !projection.primary.isEmpty {
                        ZStack {
                            MapDrawing(projection: projection, analysis: clock.analysis, comparison: clock.comparison)
                            MapMarker(clock: clock, projection: projection)
                        }
                        .contentShape(Rectangle())
                        .gesture(SpatialTapGesture().onEnded { value in
                            candidates = projection.candidates(at: value.location, size: mapGeo.size)
                            if candidates.count == 1 { clock.seek(candidates[0]) }
                            else if candidates.count > 1 { choosing = true }
                        })
                    } else if clock.overview.busy || (clock.displayData != nil && (projection == nil || projectedDrive != clock.displayData.map({ ObjectIdentifier($0.plan) }))) {
                        ProgressView("경로 준비 중").controlSize(.small)
                    } else if let problem = clock.overview.problem {
                        Text(problem).font(.caption).foregroundStyle(.secondary)
                    } else {
                        ContentUnavailableView("GPS 데이터 없음", systemImage: "location.slash")
                    }
                }
                HStack(spacing: 5) {
                    Circle().fill(.cyan).frame(width: 7, height: 7)
                    Text("현재 위치")
                    Circle().fill(Color.accentColor).frame(width: 7, height: 7)
                    Text("분석 구간")
                    Spacer()
                    if !compact { Text("경로를 클릭해 시점 이동") }
                }.font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id:[clock.displayData.map(ObjectIdentifier.init),clock.comparisonData.map(ObjectIdentifier.init)]) {
            guard let drive=clock.displayData else{return}
            let other=clock.comparisonData
            let worker = Task.detached(priority:.utility) { GPSProjection(drive,other:other) }
            let value = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            projection = value; projectedDrive = ObjectIdentifier(drive.plan)
        }
        .confirmationDialog("이 위치의 시점 선택", isPresented: $choosing, titleVisibility: .visible) {
            ForEach(Array(candidates.enumerated()), id: \.offset) { _, t in
                Button(RouteClock.timestamp(t, precise: true)) { clock.seek(t) }
            }
            Button("취소", role: .cancel) {}
        } message: { Text("경로가 겹치는 위치입니다. 이동할 시점을 선택하세요.") }
    }
}
