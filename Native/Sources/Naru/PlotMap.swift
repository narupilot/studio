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

struct RouteMap: View {
    let clock: RouteClock
    @State private var candidates: [Double] = []
    @State private var choosing = false

    private func project(_ p: CGPoint, size: CGSize) -> CGPoint {
        CGPoint(x: 12 + p.x * max(1, size.width - 24), y: 12 + p.y * max(1, size.height - 24))
    }
    private func routePath(_ size: CGSize, end: Double, comparison: Bool = false) -> Path {
        var path = Path()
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
                        for i in 0...150 {
                            let t = a + (b - a) * Double(i) / 150
                            let p = project(routePoint(t, duration: clock.duration), size: size)
                            if i == 0 { section.move(to: p) } else { section.addLine(to: p) }
                        }
                        context.stroke(section, with: .color(.orange), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    }
                    context.stroke(routePath(size, end: clock.time), with: .color(.cyan), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                    let current = project(routePoint(clock.time, duration: clock.duration), size: size)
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
