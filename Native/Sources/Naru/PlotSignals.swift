import SwiftUI
import Foundation

#if DEBUG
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

#endif

/// All on-screen reads use the imported drive whenever one is present.
@MainActor func plotValue(_ path: String, clock: RouteClock, at time: Double) -> Double? {
    if let drive = clock.drive { return clock.cursor.value(path,at:time,source:drive) }
    #if DEBUG
    return sample(path, at: time)
    #else
    return nil
    #endif
}

@MainActor func plotUnit(_ path: String, clock: RouteClock) -> String {
    if let drive = clock.drive { return drive.unit(path) }
    #if DEBUG
    return signalUnit(path)
    #else
    return ""
    #endif
}

private func signalColor(_ index: Int) -> Color {
    let colors: [Color] = [.cyan, .orange, .purple, .green, .pink]
    return colors[index % colors.count]
}

private func plotTime(_ t: Double) -> String {
    let s = max(0, Int(t.rounded()))
    return String(format: "%02d:%02d", s / 60, s % 60)
}

private struct PlotRequest: Equatable {
    let drive,other,route: ObjectIdentifier?
    let paths: [String]
    let range: ClosedRange<Double>
    let comparison: Bool
    let pixels:Int
}

private struct PlotLine: Sendable {
    let limits: ClosedRange<Double>
    let primary: Path
    let comparison: Path
}

private func plotLimits(_ points: [SamplePoint]) -> ClosedRange<Double> {
    var lo = Double.infinity, hi = -Double.infinity
    for point in points where point.value.isFinite {
        lo = min(lo, point.value); hi = max(hi, point.value)
    }
    guard lo.isFinite, hi.isFinite else { return 0...1 }
    let pad = max((hi - lo) * 0.12, 0.1)
    return (lo - pad)...(hi + pad)
}

/// Keep discontinuities when converting samples to a normalized path.
func normalizedSignalPath(_ points: [SamplePoint], range: ClosedRange<Double>, limits: ClosedRange<Double>, pixels: Int = 700) -> Path {
    guard range.upperBound > range.lowerBound, limits.upperBound > limits.lowerBound else { return Path() }
    let deltas = zip(points, points.dropFirst()).map { $1.t - $0.t }.filter { $0 > 0 }.sorted()
    let median = deltas.isEmpty ? 0 : deltas[deltas.count / 2]
    let gap = max(0.05, median * 5, (range.upperBound - range.lowerBound) / Double(max(1, pixels)) * 8)
    var result = Path()
    var previous: Double?
    for p in points {
        guard p.t.isFinite, p.value.isFinite else { previous = nil; continue }
        let point = CGPoint(x: (p.t - range.lowerBound) / (range.upperBound - range.lowerBound),
                            y: (limits.upperBound - p.value) / (limits.upperBound - limits.lowerBound))
        if !p.startsRun, let previous, p.t >= previous, p.t - previous <= gap { result.addLine(to: point) }
        else { result.move(to: point) }
        previous = p.t
    }
    return result
}

private func makePlotLines(_ drive: DriveData?, comparing:DriveData?, request: PlotRequest) -> [PlotLine] {
    guard let drive else { return [] }
    return request.paths.compactMap { path in
        guard !Task.isCancelled else { return nil }
        let primary = drive.series(path, in: request.range, pixels: request.pixels)
        let other = request.comparison ? (comparing?.series(path, in: request.range, pixels: request.pixels) ?? []) : []
        let limits = plotLimits(primary + other)
        return PlotLine(limits: limits,
            primary: normalizedSignalPath(primary, range: request.range, limits: limits),
            comparison: normalizedSignalPath(other, range: request.range, limits: limits))
    }
}

private struct PlotGeometry {
    let rect: CGRect
    init(_ size: CGSize) {
        let left: CGFloat = size.width < 380 ? 44 : 58
        let bottom: CGFloat = size.height < 120 ? 20 : 27
        rect = CGRect(x: left, y: 9, width: max(1, size.width - left - 12), height: max(1, size.height - 9 - bottom))
    }
    var transform: CGAffineTransform {
        CGAffineTransform(a: rect.width, b: 0, c: 0, d: rect.height, tx: rect.minX, ty: rect.minY)
    }
    func time(_ x: CGFloat, range: ClosedRange<Double>) -> Double {
        let f = Double(min(1, max(0, (x - rect.minX) / rect.width)))
        return range.lowerBound + f * (range.upperBound - range.lowerBound)
    }
    func x(_ t: Double, range: ClosedRange<Double>) -> CGFloat {
        rect.minX + CGFloat((t - range.lowerBound) / max(0.000001, range.upperBound - range.lowerBound)) * rect.width
    }
}

private struct PlotDrawing: View {
    let drive: DriveData?
    let other:DriveData?
    let paths: [String]
    let range: ClosedRange<Double>
    let comparison: Bool
    let analysis: ClosedRange<Double>
    let selected: Int
    let manual: ClosedRange<Double>?
    let pixels:Int
    @State private var rendered: PlotRequest?
    @State private var lines: [PlotLine] = []
    private var request: PlotRequest {
        PlotRequest(drive:drive.map(ObjectIdentifier.init),other:other.map(ObjectIdentifier.init),route:drive.map{ObjectIdentifier($0.plan)},paths: paths, range: range, comparison: comparison,pixels:pixels)
    }
    var body: some View {
        let reusable = rendered?.route == request.route && rendered?.paths == request.paths && rendered?.comparison == request.comparison
        let current = reusable ? lines : []
        let sourceRange = reusable ? (rendered?.range ?? range) : range
        let limits = manual ?? (current.indices.contains(selected) ? current[selected].limits : 0...1)
        Canvas { context, size in
            let g = PlotGeometry(size), r = g.rect
            func label(_ value: String, at point: CGPoint, anchor: UnitPoint) {
                context.draw(Text(value).font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary), at: point, anchor: anchor)
            }
            let divisions = r.height < 100 ? 2 : 4
            var grid = Path()
            for i in 0...divisions {
                let f = Double(i) / Double(divisions), y = r.minY + r.height * f
                grid.move(to: CGPoint(x: r.minX, y: y)); grid.addLine(to: CGPoint(x: r.maxX, y: y))
                label(String(format: "%.1f", limits.upperBound - f * (limits.upperBound - limits.lowerBound)),
                      at: CGPoint(x: r.minX - 6, y: y), anchor: .trailing)
            }
            let count = r.width < 300 ? 3 : 4
            for i in 0...count {
                let t = range.lowerBound + Double(i) / Double(count) * (range.upperBound - range.lowerBound)
                let x = g.x(t, range: range)
                grid.move(to: CGPoint(x: x, y: r.minY)); grid.addLine(to: CGPoint(x: x, y: r.maxY))
                let tick = range.upperBound - range.lowerBound < 20 ? RouteClock.timestamp(t, precise: true) : plotTime(t)
                label(tick, at: CGPoint(x: x, y: r.maxY + 7), anchor: i == 0 ? .topLeading : (i == count ? .topTrailing : .top))
            }
            context.stroke(grid, with: .color(.secondary.opacity(0.16)), lineWidth: 1)
            var clipped = context
            clipped.clip(to: Path(r))
            let a = max(range.lowerBound, analysis.lowerBound), b = min(range.upperBound, analysis.upperBound)
            if b > a && (a > range.lowerBound || b < range.upperBound) {
                clipped.fill(Path(CGRect(x: g.x(a, range: range), y: r.minY, width: g.x(b, range: range) - g.x(a, range: range), height: r.height)),
                             with: .color(.accentColor.opacity(0.12)))
            }
            for (index, line) in current.enumerated() {
                let isManual = manual != nil && index == selected
                let transform: CGAffineTransform
                if isManual {
                    // Map the stored automatic limits into the selected manual scale.
                    let span = limits.upperBound - limits.lowerBound
                    let scale = (line.limits.upperBound - line.limits.lowerBound) / span
                    let offset = (limits.upperBound - line.limits.upperBound) / span
                    transform = CGAffineTransform(a: r.width, b: 0, c: 0, d: r.height * scale,
                                                  tx: r.minX, ty: r.minY + r.height * offset)
                } else { transform = g.transform }
                // Reproject the previous viewport while a new range is loading.
                let xSpan = max(0.000001, range.upperBound - range.lowerBound)
                let xScale = (sourceRange.upperBound - sourceRange.lowerBound) / xSpan
                let xOffset = (sourceRange.lowerBound - range.lowerBound) / xSpan
                let projected = CGAffineTransform(a: transform.a * xScale, b: 0, c: 0, d: transform.d,
                    tx: transform.tx + r.width * xOffset, ty: transform.ty)
                clipped.stroke(line.primary.applying(projected), with: .color(signalColor(index)),
                               style: StrokeStyle(lineWidth: index == selected ? 2 : 1.5, lineCap: .round, lineJoin: .round))
                if comparison {
                    clipped.stroke(line.comparison.applying(projected), with: .color(signalColor(index).opacity(0.65)),
                                   style: StrokeStyle(lineWidth: 1.4, dash: [4, 4]))
                }
            }
        }
        .task(id: request) {
            // Coalesce rapid viewport changes during a drag.
            do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
            guard !Task.isCancelled else { return }
            let key = request, source = drive, secondary=other
            let worker = Task.detached(priority: .userInitiated) { makePlotLines(source,comparing:secondary,request:key) }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            lines = result; rendered = key
        }
    }
}

private struct PlotInteraction: View {
    let clock: RouteClock
    let range: ClosedRange<Double>
    let interaction: String
    let updateRange: (ClosedRange<Double>) -> Void
    @State private var initial: ClosedRange<Double>?
    @State private var start: Double?
    var body: some View {
        GeometryReader { geo in
            let g = PlotGeometry(geo.size)
            ZStack(alignment:.topLeading) {
                Color.clear
                Playhead(clock:clock,range:range,style:.graph)
                    .frame(width:g.rect.width,height:g.rect.height)
                    .offset(x:g.rect.minX,y:g.rect.minY).allowsHitTesting(false)
                if let hovered=clock.hover,range.contains(hovered) {
                    Path { path in
                        let x=g.x(hovered,range:range)
                        path.move(to:CGPoint(x:x,y:g.rect.minY))
                        path.addLine(to:CGPoint(x:x,y:g.rect.maxY))
                    }.stroke(.secondary,style:StrokeStyle(lineWidth:1,dash:[3,3]))
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let p): clock.hover = g.time(p.x, range: range)
                case .ended: clock.hover = nil
                }
            }
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                if initial == nil {
                    initial = range
                    start = g.time(value.startLocation.x, range: range)
                }
                guard let initial, let start else { return }
                switch interaction {
                case "이동":
                    let delta = Double(value.startLocation.x - value.location.x) / Double(g.rect.width) * (initial.upperBound - initial.lowerBound)
                    updateRange((initial.lowerBound + delta)...(initial.upperBound + delta))
                case "재생 위치": clock.seek(g.time(value.location.x, range: initial))
                default:
                    let t = g.time(value.location.x, range: initial)
                    clock.analysis = min(start, t)...max(start, t)
                }
            }.onEnded { _ in initial = nil; start = nil })
        }
    }
}

private struct PlotValueLabel: View {
    let clock:RouteClock
    let path:String
    var body:some View {
        let value=plotValue(path,clock:clock,at:clock.hover ?? clock.time)
        Text(value.map { String(format:"%.1f",$0) } ?? "—").monospacedDigit()
    }
}

private struct PlotLegend: View {
    let clock: RouteClock
    let paths: [String]
    let selected: Int
    let compact: Bool
    let select: (Int) -> Void
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                if let t=clock.hover {
                    Label(RouteClock.timestamp(t,precise:true),systemImage:"scope")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary).help("포인터 시각의 측정값")
                    if clock.cursor.pending {ProgressView().controlSize(.mini).help("원본 값 읽는 중")}
                    if let error=clock.cursor.error {Image(systemName:"exclamationmark.triangle").help(error)}
                }

                ForEach(Array(paths.enumerated()), id: \.offset) { index, path in
                    Button { select(index) } label: {
                        HStack(spacing: 4) {
                            Circle().fill(signalColor(index)).frame(width: 7, height: 7)
                            Text(path.components(separatedBy: ".").last ?? path).fontWeight(index == selected ? .semibold : .regular)
                            PlotValueLabel(clock:clock,path:path)
                            Text(plotUnit(path, clock: clock)).foregroundStyle(.secondary)
                        }.font(.system(size: compact ? 11 : 12))
                    }.buttonStyle(.plain).help(path)
                }
            }
        }.frame(height:20)
    }
}

struct SignalPlot: View {
    @Environment(\.displayScale) private var displayScale
    let clock: RouteClock
    let paths: [String]
    @State private var linked = true
    @State private var localOverview=RouteOverview()
    private var overview:RouteOverview {linked ? clock.overview:localOverview}
    private func updateLocal() {
        guard !linked,let data=clock.drive,!data.partial,data.readyTimes else{localOverview.reset();return}
        localOverview.request(OverviewSelection(paths:Set(paths)),at:localRange,seed:data)
    }
    @State private var localRange: ClosedRange<Double> = 0...60
    @State private var automatic = true
    @State private var manualLow = 0.0
    @State private var manualHigh = 100.0
    @State private var interaction = "재생 위치"
    @State private var selected = 0
    @State private var showAnalysis = false
    @State private var showAxisSettings = false
    private var range: ClosedRange<Double> { linked ? clock.viewport : localRange }
    private var primary: String { paths.indices.contains(selected) ? paths[selected] : (paths.first ?? "") }
    private func updateRange(_ proposed: ClosedRange<Double>) {
        let duration = max(0.1, clock.duration)
        let span = min(duration, max(min(2, duration), proposed.upperBound - proposed.lowerBound))
        let lower = min(max(0, proposed.lowerBound), duration - span)
        if linked { clock.viewport = lower...(lower + span) } else { localRange = lower...(lower + span) }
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
    private func initializeManual() {
        guard let drive = overview.primary ?? clock.drive else { return }
        let path = primary, range = self.range
        Task {
            let result = await Task.detached {
                let points = drive.series(path, in: range, pixels: 700)
                return plotLimits(points)
            }.value
            guard !automatic, primary == path, range == self.range else { return }
            manualLow = result.lowerBound; manualHigh = result.upperBound
        }
    }
    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.height < 350 || geo.size.width < 380
            // Reuse the current paths for small live-resize changes. A Retina
            // viewport can resolve more extrema than a narrow single-scale one.
            let width=PlotGeometry(geo.size).rect.width
            let budget=Int(min(8192,max(128,ceil(width*displayScale/128)*128)))
            VStack(alignment: .leading, spacing: compact ? 3 : 8) {
                HStack(spacing: 6) {
                PlotLegend(clock: clock, paths: paths, selected: selected, compact: compact) { index in
                    selected = index
                    if !automatic { initializeManual() }
                }
                    if overview.busy {ProgressView().controlSize(.mini).help("표시 범위의 주행 신호를 읽고 있습니다")}
                    if let problem=overview.problem {Image(systemName:"exclamationmark.triangle").foregroundStyle(.orange).help(problem)}
                    Button {showAnalysis=true} label: {Label("분석",systemImage:"waveform.path.ecg")}
                        .buttonStyle(.borderless).controlSize(.small).fixedSize()
                        .help("통계 · 스펙트럼 · 상관 분석")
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
                }
                ZStack {
                    PlotDrawing(drive: overview.primary ?? clock.drive,other:overview.secondary ?? clock.drive?.comparison,paths: paths, range: range, comparison: clock.comparison,
                                analysis: clock.analysis, selected: selected,
                                manual: automatic ? nil : manualLow...max(manualLow + 0.01, manualHigh),pixels:budget)
                    PlotInteraction(clock: clock, range: range, interaction: interaction, updateRange: updateRange)
                }.frame(minHeight: compact ? 35 : 165, maxHeight: .infinity)
            }
        }
        .onChange(of: linked) { old, new in
            if old && !new { localRange = clock.viewport }
            if !old && new { clock.viewport = localRange }
            updateLocal()
        }
        .onChange(of: localRange) { _,_ in updateLocal() }
        .onChange(of: paths) { _,_ in updateLocal() }
        .onChange(of: clock.drive.map(ObjectIdentifier.init)) { _,_ in if !linked {updateLocal()} }
        .onDisappear {localOverview.reset()}
        .onChange(of: automatic) { _, enabled in if !enabled { initializeManual() } }
        .sheet(isPresented: $showAnalysis) { AnalysisPanel(clock: clock, initialPath: primary) }
    }
}
