import SwiftUI
import Foundation

private func signalKey(_ path: String) -> String {
    if path.contains("vEgo") { return "speed" }
    if path.contains("steeringAngle") { return "steer" }
    if path.contains("aEgo") { return "accel" }
    if path.contains("targetSpeed") { return "target" }
    if path == "route.distance" { return "distance" }
    if path == "route.time" { return "time" }
    return ""
}

private func cadence(_ path: String) -> Double {
    switch signalKey(path) {
    case "speed", "accel": return 0.1
    case "steer": return 0.05
    default: return 0.5
    }
}

/// Synthetic, independently sampled telemetry. Speed is expressed in km/h.
func sample(_ path: String, at time: Double) -> Double? {
    guard time.isFinite, time >= 0 else { return nil }
    let t = floor((time + 0.000001) / cadence(path)) * cadence(path)
    switch signalKey(path) {
    case "speed":
        guard !(226.8...244.8).contains(time) else { return nil }
        return 63 + 10 * sin(t / 15) + 4 * sin(t / 4.7) + 1.4 * sin(t / 1.7)
    case "steer": return 19 * sin(t / 5.5) + 8 * sin(t / 2.9) + 3 * sin(t / 1.1)
    case "accel": return 0.9 * cos(t / 5.5) + 0.45 * sin(t / 2.7)
    case "target": return 70 + 5 * sin(floor(t / 5) * 0.45)
    case "distance": return 63 * t / 3600
    case "time": return t
    default: return nil
    }
}

private func comparisonSample(_ path: String, at time: Double) -> Double? {
    guard let value = sample(path, at: time) else { return nil }
    switch signalKey(path) {
    case "speed": return value + 2.5 * cos(time / 12)
    case "steer": return value + 3 * cos(time / 7)
    case "accel": return value + 0.15 * sin(time / 8)
    case "target": return value + 2
    default: return value
    }
}

func signalUnit(_ path: String) -> String {
    switch signalKey(path) {
    case "speed", "target": return "km/h"
    case "steer": return "°"
    case "accel": return "m/s²"
    case "distance": return "km"
    case "time": return "s"
    default: return ""
    }
}

/// All on-screen reads use the imported drive whenever one is present.
@MainActor func plotValue(_ path: String, clock: RouteClock, at time: Double) -> Double? {
    if let drive = clock.drive { return drive.value(path, at: time) }
    return sample(path, at: time)
}

@MainActor func plotUnit(_ path: String, clock: RouteClock) -> String {
    if let drive = clock.drive { return drive.unit(path) }
    return signalUnit(path)
}

private struct PlotDatum {
    let t: Double
    let value: Double
}

@MainActor private func plotData(_ path: String, clock: RouteClock, range: ClosedRange<Double>, comparison: Bool = false) -> [PlotDatum] {
    if let drive = clock.drive {
        let source: DriveData
        if comparison {
            guard let other = drive.comparison else { return [] }
            source = other
        } else { source = drive }
        return source.series(path, in: range, pixels: 700).map { PlotDatum(t: $0.t, value: $0.value) }
    }
    let step = max(cadence(path), (range.upperBound - range.lowerBound) / 700)
    var result: [PlotDatum] = []
    var t = range.lowerBound
    while t <= range.upperBound {
        let v = comparison ? comparisonSample(path, at: t) : sample(path, at: t)
        if let v { result.append(PlotDatum(t: t, value: v)) }
        t += step
    }
    return result
}

private func plotGapThreshold(_ points: [PlotDatum], span: Double) -> Double {
    let deltas = zip(points, points.dropFirst()).map { $1.t - $0.t }.filter { $0 > 0 }.sorted()
    let median = deltas.isEmpty ? 0 : deltas[deltas.count / 2]
    return max(0.05, median * 5, span / 700 * 8)
}

private func signalColor(_ index: Int) -> Color {
    let colors: [Color] = [.cyan, .orange, .purple, .green, .pink]
    return colors[index % colors.count]
}

private func plotTime(_ t: Double) -> String {
    let seconds = max(0, Int(t.rounded()))
    return String(format: "%02d:%02d", seconds / 60, seconds % 60)
}

struct SignalPlot: View {
    let clock: RouteClock
    let paths: [String]
    @State private var linked = true
    @State private var localRange: ClosedRange<Double> = 0...60
    @State private var automatic = true
    @State private var manualLow = 0.0
    @State private var manualHigh = 100.0
    @State private var interaction = "분석"
    @State private var dragStart: Double?
    @State private var dragRange: ClosedRange<Double>?
    @State private var selected = 0
    @State private var showAxisSettings = false
    @State private var showAnalysis = false

    private var range: ClosedRange<Double> { linked ? clock.viewport : localRange }
    private var primary: String { paths.indices.contains(selected) ? paths[selected] : (paths.first ?? "") }
    private func updateRange(_ proposed: ClosedRange<Double>) {
        let duration = max(0.1, clock.duration)
        let span = min(duration, max(min(2, duration), proposed.upperBound - proposed.lowerBound))
        let lower = min(max(0, proposed.lowerBound), duration - span)
        let result = lower...(lower + span)
        if linked { clock.viewport = result } else { localRange = result }
    }
    private func zoom(_ factor: Double) {
        let center = (range.lowerBound + range.upperBound) / 2
        let half = (range.upperBound - range.lowerBound) * factor / 2
        updateRange((center - half)...(center + half))
    }
    private func pan(_ direction: Double) {
        let delta = (range.upperBound - range.lowerBound) * 0.5 * direction
        updateRange((range.lowerBound + delta)...(range.upperBound + delta))
    }
    private func bounds(_ path: String, useManual: Bool = true) -> ClosedRange<Double> {
        if useManual && !automatic && path == primary {
            let low = manualLow.isFinite ? manualLow : 0
            let high = manualHigh.isFinite ? manualHigh : low + 1
            return low...max(low + 0.01, high)
        }
        var lo = Double.infinity
        var hi = -Double.infinity
        let points = plotData(path, clock: clock, range: range)
        for p in points where p.value.isFinite { lo = min(lo, p.value); hi = max(hi, p.value) }
        if clock.comparison {
            for p in plotData(path, clock: clock, range: range, comparison: true) where p.value.isFinite {
                lo = min(lo, p.value); hi = max(hi, p.value)
            }
        }
        if !lo.isFinite || !hi.isFinite { return 0...1 }
        let pad = max((hi - lo) * 0.12, 0.1)
        return (lo - pad)...(hi + pad)
    }
    private func timeAt(_ x: CGFloat, width: CGFloat) -> Double {
        TimeAxis(range: range, width: Double(width)).time(Double(min(max(0, x), width)))
    }
    private func render(_ context: inout GraphicsContext, size: CGSize) {
        let left: CGFloat = size.width < 380 ? 44 : 58
        let bottom: CGFloat = size.height < 120 ? 20 : 27, top: CGFloat = 9
        let width = max(1, size.width - left - 12)
        let height = max(1, size.height - top - bottom)
        let rect = CGRect(x: left, y: top, width: width, height: height)
        let axis = TimeAxis(range: range, width: Double(width))
        let limits = bounds(primary)
        func x(_ t: Double) -> CGFloat { left + CGFloat(axis.x(t)) }
        func y(_ v: Double, _ b: ClosedRange<Double>) -> CGFloat {
            top + height * CGFloat((b.upperBound - v) / (b.upperBound - b.lowerBound))
        }
        func label(_ value: String, at point: CGPoint, anchor: UnitPoint) {
            context.draw(Text(value).font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary), at: point, anchor: anchor)
        }
        let divisions = height < 100 ? 2 : 4
        for i in 0...divisions {
            let fraction = Double(i) / Double(divisions)
            let yy = top + height * CGFloat(fraction)
            var line = Path()
            line.move(to: CGPoint(x: left, y: yy)); line.addLine(to: CGPoint(x: left + width, y: yy))
            context.stroke(line, with: .color(.secondary.opacity(0.18)), lineWidth: 1)
            let value = limits.upperBound - fraction * (limits.upperBound - limits.lowerBound)
            label(String(format: "%.1f", value), at: CGPoint(x: left - 6, y: yy), anchor: .trailing)
        }
        let xDivisions = width < 300 ? 3 : 4
        for i in 0...xDivisions {
            let t = range.lowerBound + Double(i) / Double(xDivisions) * (range.upperBound - range.lowerBound)
            let xx = x(t)
            var line = Path()
            line.move(to: CGPoint(x: xx, y: top)); line.addLine(to: CGPoint(x: xx, y: top + height))
            context.stroke(line, with: .color(.secondary.opacity(0.14)), lineWidth: 1)
            let tick = range.upperBound - range.lowerBound < 20
                ? String(format: "%02d:%04.1f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60))
                : plotTime(t)
            label(tick, at: CGPoint(x: xx, y: top + height + 7), anchor: i == 0 ? .topLeading : (i == xDivisions ? .topTrailing : .top))
        }
        var clipped = context
        clipped.clip(to: Path(rect))
        let a = max(range.lowerBound, clock.analysis.lowerBound)
        let b = min(range.upperBound, clock.analysis.upperBound)
        if b > a {
            clipped.fill(Path(CGRect(x: x(a), y: top, width: x(b) - x(a), height: height)), with: .color(.accentColor.opacity(0.13)))
        }
        for (index, path) in paths.enumerated() {
            let limit = bounds(path)
            func drawSeries(_ points: [PlotDatum], comparison: Bool) {
                let threshold = plotGapThreshold(points, span: range.upperBound - range.lowerBound)
                var line = Path()
                var previous: Double?
                for p in points where p.value.isFinite {
                    let point = CGPoint(x: x(p.t), y: y(p.value, limit))
                    if let previous, p.t - previous <= threshold { line.addLine(to: point) }
                    else { line.move(to: point) }
                    previous = p.t
                }
                let style = StrokeStyle(lineWidth: comparison ? 1.4 : (index == selected ? 2 : 1.5), lineCap: .round, lineJoin: .round, dash: comparison ? [4, 4] : [])
                clipped.stroke(line, with: .color(signalColor(index).opacity(comparison ? 0.65 : 1)), style: style)
            }
            drawSeries(plotData(path, clock: clock, range: range), comparison: false)
            if clock.comparison { drawSeries(plotData(path, clock: clock, range: range, comparison: true), comparison: true) }
        }
        for (t, color) in [(clock.time, Color.primary), (clock.hover ?? -1, Color.secondary)] where t >= range.lowerBound && t <= range.upperBound {
            var cursor = Path()
            cursor.move(to: CGPoint(x: x(t), y: top)); cursor.addLine(to: CGPoint(x: x(t), y: top + height))
            clipped.stroke(cursor, with: .color(color.opacity(0.85)), style: StrokeStyle(lineWidth: 1, dash: color == .secondary ? [3, 3] : []))
        }
    }
    private var plotCanvas: some View {
GeometryReader { geo in
                let inset: CGFloat = geo.size.width < 380 ? 44 : 58
                let w = max(1, geo.size.width - inset - 12)
                Canvas { ctx, size in
                    var context = ctx
                    render(&context, size: size)
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let p): clock.hover = timeAt(p.x - inset, width: w)
                    case .ended: clock.hover = nil
                    }
                }
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    let current = timeAt(value.location.x - inset, width: w)
                    if dragStart == nil {
                        dragStart = timeAt(value.startLocation.x - inset, width: w)
                        dragRange = range
                    }
                    guard let start = dragStart else { return }
                    switch interaction {
                    case "이동":
                        if let initial = dragRange {
                            let delta = Double(value.startLocation.x - value.location.x) / Double(w) * (initial.upperBound - initial.lowerBound)
                            updateRange((initial.lowerBound + delta)...(initial.upperBound + delta))
                        }
                    case "재생 위치": clock.seek(current)
                    default: clock.analysis = min(start, current)...max(start, current)
                    }
                }.onEnded { _ in dragStart = nil; dragRange = nil })
            }
    }

    private func shortName(_ path: String) -> String {
        switch signalKey(path) {
        case "speed": return "속도"
        case "steer": return "조향"
        case "accel": return "가속"
        case "target": return "목표"
        default: return path.components(separatedBy: ".").last ?? path
        }
    }

    private func select(_ index: Int, path: String) {
        selected = index
        if !automatic {
            let b = bounds(path, useManual: false)
            manualLow = b.lowerBound; manualHigh = b.upperBound
        }
    }

    private var compactBody: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text("신호 분석").font(.system(size: 11, weight: .semibold))
                Spacer(minLength: 0)
                Menu {
                    Button("확대") { zoom(0.5) }
                    Button("축소") { zoom(2) }
                    Button("이전 구간") { pan(-1) }
                    Button("다음 구간") { pan(1) }
                    Button("시간축 초기화") { updateRange(0...max(0.1, clock.duration)) }
                    Button("통계 · 스펙트럼 · 상관 분석") { showAnalysis = true }
                    Divider()
                    Picker("드래그", selection: $interaction) {
                        Text("분석").tag("분석")
                        Text("이동").tag("이동")
                        Text("재생 위치").tag("재생 위치")
                    }
                    Toggle("시간축 연결", isOn: $linked)
                    Toggle("자동 Y축", isOn: $automatic)
                } label: { Image(systemName: "slider.horizontal.3") }
                .menuStyle(.borderlessButton).fixedSize().help("그래프 설정")
                if !automatic {
                    Button { showAxisSettings.toggle() } label: { Image(systemName: "arrow.up.and.down") }
                        .buttonStyle(.plain)
                        .popover(isPresented: $showAxisSettings) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Y축 범위 · \(plotUnit(primary, clock: clock))").font(.headline)
                                TextField("최소", value: $manualLow, format: .number)
                                TextField("최대", value: $manualHigh, format: .number)
                            }.padding(12).frame(width: 190)
                        }
                }
                Text(plotTime(clock.hover ?? clock.time))
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
            }
            plotCanvas.frame(minHeight: 35, maxHeight: .infinity)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 9) {
                    ForEach(Array(paths.enumerated()), id: \.offset) { index, path in
                        Button { select(index, path: path) } label: {
                            HStack(spacing: 3) {
                                Circle().fill(signalColor(index)).frame(width: 6, height: 6)
                                Text(shortName(path)).fontWeight(index == selected ? .semibold : .regular)
                                Text(plotValue(path, clock: clock, at: clock.hover ?? clock.time).map { String(format: "%.1f", $0) } ?? "—")
                                    .monospacedDigit()
                                Text(plotUnit(path, clock: clock)).foregroundStyle(.secondary)
                            }.font(.system(size: 10))
                        }.buttonStyle(.plain).help(path)
                    }
                    if clock.drive == nil && paths.contains(where: { signalKey($0) == "speed" }) && clock.analysis.upperBound >= 226.8 && clock.analysis.lowerBound <= 244.8 {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                            .help("분석 구간에 속도 데이터 공백이 포함됩니다.")
                    }
                }
            }.frame(height: 17)
        }
        .onChange(of: linked) { old, new in
            if old && !new { localRange = clock.viewport }
            if !old && new { clock.viewport = localRange }
        }
        .onChange(of: automatic) { _, enabled in
            if !enabled {
                let b = bounds(primary, useManual: false)
                manualLow = b.lowerBound; manualHigh = b.upperBound
            }
        }
    }

    var body: some View {
        let _ = clock.drive?.revision
        GeometryReader { geo in
            if geo.size.height < 350 || geo.size.width < 380 {
                compactBody
            } else {
                regularBody
            }
        }
        .sheet(isPresented: $showAnalysis) { AnalysisPanel(clock: clock, initialPath: primary) }
    }

    private var regularBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("신호 분석").font(.headline)
                Spacer()
                Toggle("시간축 연결", isOn: $linked).toggleStyle(.switch).controlSize(.small)
                    .onChange(of: linked) { old, new in
                        if old && !new { localRange = clock.viewport }
                        if !old && new { clock.viewport = localRange }
                    }
            }
            HStack(spacing: 8) {
                Button { pan(-1) } label: { Image(systemName: "chevron.left") }.help("이전 구간")
                Button { pan(1) } label: { Image(systemName: "chevron.right") }.help("다음 구간")
                Button { zoom(0.5) } label: { Image(systemName: "plus.magnifyingglass") }.help("시간축 확대")
                Button { zoom(2) } label: { Image(systemName: "minus.magnifyingglass") }.help("시간축 축소")
                Button("초기화") { updateRange(0...max(0.1, clock.duration)) }
                Button("분석 도구") { showAnalysis = true }
                Spacer()
                Picker("드래그", selection: $interaction) {
                    Text("분석").tag("분석")
                    Text("이동").tag("이동")
                    Text("재생 위치").tag("재생 위치")
                }.pickerStyle(.menu).fixedSize()
            }.controlSize(.small)
            plotCanvas.frame(minHeight: 165, idealHeight: 220)
            HStack {
                Text("Y축 · \(plotUnit(primary, clock: clock))").font(.caption).foregroundStyle(.secondary)
                Toggle("자동 범위", isOn: $automatic).toggleStyle(.checkbox).font(.caption)
                    .onChange(of: automatic) { _, enabled in
                        if !enabled {
                            let b = bounds(primary, useManual: false)
                            manualLow = b.lowerBound; manualHigh = b.upperBound
                        }
                    }
                if !automatic {
                    TextField("최소", value: $manualLow, format: .number).frame(width: 52)
                    TextField("최대", value: $manualHigh, format: .number).frame(width: 52)
                }
                Spacer()
                if let hover = clock.hover { Text(plotTime(hover)).font(.caption.monospacedDigit()) }
            }
            ForEach(Array(paths.enumerated()), id: \.offset) { index, path in
                Button {
                    selected = index
                    if !automatic {
                        let b = bounds(path, useManual: false)
                        manualLow = b.lowerBound; manualHigh = b.upperBound
                    }
                } label: {
                    HStack {
                        Circle().fill(signalColor(index)).frame(width: 8, height: 8)
                        Text(path).font(.caption.monospaced())
                        if selected == index { Image(systemName: "checkmark.circle.fill").font(.caption) }
                        Spacer()
                        Text(plotValue(path, clock: clock, at: clock.hover ?? clock.time).map { String(format: "%.1f %@", $0, plotUnit(path, clock: clock)) } ?? "데이터 없음")
                            .font(.caption.monospacedDigit())
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            if clock.drive == nil && paths.contains(where: { signalKey($0) == "speed" }) && clock.analysis.upperBound >= 226.8 && clock.analysis.lowerBound <= 244.8 {
                Label("분석 구간에 속도 데이터 공백이 포함됩니다.", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            Text("각 신호는 개별 Y축 범위를 사용합니다. 신호를 선택하면 해당 축이 표시됩니다.")
                .font(.caption).foregroundStyle(.secondary)
            if clock.comparison {
                Text("점선은 비교 주행 신호입니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
