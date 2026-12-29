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
    let colors: [Color] = [.blue, .orange, .purple, .green, .pink, .teal, .indigo, .brown]
    return colors[index % colors.count]
}

private func plotTime(_ t: Double) -> String {
    let s = max(0, Int(t.rounded()))
    return String(format: "%02d:%02d", s / 60, s % 60)
}

private struct PlotRequest: Equatable {
    let drive, other, route: ObjectIdentifier?
    let paths: [String]
    let units: [String]
    let selected: String
    let range: ClosedRange<Double>
    let comparison: Bool
    let pixels: Int
}

private struct PlotLine: Sendable {
    let index: Int
    let key: String
    let primary: Path
    let comparison: Path
}

private struct PlotResult: Sendable {
    var keys: [String] = []
    var limits: [String: ClosedRange<Double>] = [:]
    var lines: [PlotLine] = []
}

/// Keep discontinuities when converting samples to a normalized path.
func normalizedSignalPath(_ points: [SamplePoint], range: ClosedRange<Double>, limits: ClosedRange<Double>, pixels: Int = 700, recordedGaps: Bool = false) -> Path {
    guard range.upperBound > range.lowerBound, limits.upperBound > limits.lowerBound else { return Path() }
    let deltas = recordedGaps ? [] : zip(points, points.dropFirst()).map { $1.t - $0.t }.filter { $0 > 0 }.sorted()
    let median = deltas.isEmpty ? 0 : deltas[deltas.count / 2]
    let gap = max(0.05, median * 5, (range.upperBound - range.lowerBound) / Double(max(1, pixels)) * 8)
    var result = Path()
    var previous: Double?
    for p in points {
        guard p.t.isFinite, p.value.isFinite else { previous = nil; continue }
        let point = CGPoint(x: (p.t - range.lowerBound) / (range.upperBound - range.lowerBound),
                            y: (limits.upperBound - p.value) / (limits.upperBound - limits.lowerBound))
        if !p.startsRun, let previous, p.t >= previous, recordedGaps || p.t - previous <= gap { result.addLine(to: point) }
        else { result.move(to: point) }
        previous = p.t
    }
    return result
}

private func makePlotLines(_ drive: DriveData?, comparing: DriveData?, request: PlotRequest) -> PlotResult {
    guard let drive else { return PlotResult() }
    var samples: [(Int, [SamplePoint], [SamplePoint])] = []
    var available = Set<String>()
    var limits: [String: ClosedRange<Double>] = [:]
    for (index, path) in request.paths.enumerated() {
        guard !Task.isCancelled else { return PlotResult() }
        let primary = drive.series(path, in: request.range, pixels: request.pixels)
        let other = request.comparison ? (comparing?.series(path, in: request.range, pixels: request.pixels) ?? []) : []
        guard let limit = PlotUnits.merged(PlotUnits.limits(primary), PlotUnits.limits(other)) else { continue }
        available.insert(path)
        let key = PlotUnits.key(path: path, unit: request.units[index])
        limits[key] = PlotUnits.merged(limits[key], limit)
        samples.append((index, primary, other))
    }
    let keys = PlotUnits.visibleKeys(paths: request.paths, units: request.units, selected: request.selected, available: available)
    let lines = samples.compactMap { index, primary, other -> PlotLine? in
        let key = PlotUnits.key(path: request.paths[index], unit: request.units[index])
        guard keys.contains(key), let limit = limits[key] else { return nil }
        return PlotLine(index: index, key: key,
            primary: normalizedSignalPath(primary, range: request.range, limits: limit, recordedGaps:true),
            comparison: normalizedSignalPath(other, range: request.range, limits: limit, recordedGaps:true))
    }
    return PlotResult(keys: keys, limits: limits, lines: lines)
}

private struct PlotGeometry {
    let rect: CGRect
    init(_ size: CGSize, dual: Bool = false) {
        // Symmetric gutters keep the playhead in the same column for
        // stacked plots, even when only one plot has a second unit.
        let left: CGFloat = size.width < 380 ? 50 : 62
        let right = left
        let top: CGFloat = 22
        let bottom: CGFloat = size.height < 120 ? 20 : 27
        rect = CGRect(x: left, y: top, width: max(1, size.width - left - right), height: max(1, size.height - top - bottom))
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

private func axisNumber(_ value: Double) -> String {
    let magnitude = abs(value)
    if magnitude >= 10000 || (magnitude > 0 && magnitude < 0.001) { return String(format: "%.1e", value) }
    if magnitude >= 100 { return String(format: "%.0f", value) }
    if magnitude >= 10 { return String(format: "%.1f", value) }
    return String(format: "%.2f", value)
}

private struct PlotDrawing: View {
    let drive: DriveData?
    let other: DriveData?
    let paths: [String]
    let units: [String]
    let selected: String
    let range: ClosedRange<Double>
    let comparison: Bool
    let analysis: ClosedRange<Double>
    let manual: [String: ClosedRange<Double>]
    let pixels: Int
    let dual: Bool
    let reportLimits: ([String: ClosedRange<Double>]) -> Void
    @State private var rendered: PlotRequest?
    @State private var result = PlotResult()

    private var request: PlotRequest {
        PlotRequest(drive: drive.map(ObjectIdentifier.init), other: other.map(ObjectIdentifier.init),
                    route: drive.map { ObjectIdentifier($0.plan) }, paths: paths, units: units,
                    selected: selected, range: range, comparison: comparison, pixels: pixels)
    }
    var body: some View {
        let reusable = rendered?.route == request.route && rendered?.paths == paths &&
            rendered?.units == units && rendered?.comparison == comparison
        let current = reusable ? result : PlotResult()
        let sourceRange = reusable ? (rendered?.range ?? range) : range
        Canvas { context, size in
            let g = PlotGeometry(size, dual: dual), r = g.rect
            func label(_ value: String, at point: CGPoint, anchor: UnitPoint, color: Color = .secondary) {
                context.draw(Text(value).font(.system(size: 10, design: .monospaced)).foregroundColor(color), at: point, anchor: anchor)
            }
            let divisions = r.height < 100 ? 2 : 4
            var grid = Path()
            for i in 0...divisions {
                let f = Double(i) / Double(divisions), y = r.minY + r.height * f
                grid.move(to: CGPoint(x: r.minX, y: y)); grid.addLine(to: CGPoint(x: r.maxX, y: y))
                for (side, key) in current.keys.enumerated() {
                    guard let limits = manual[key] ?? current.limits[key] else { continue }
                    let value = limits.upperBound - f * (limits.upperBound - limits.lowerBound)
                    label(axisNumber(value), at: CGPoint(x: side == 0 ? r.minX - 5 : r.maxX + 5, y: y),
                          anchor: side == 0 ? .trailing : .leading)
                }
            }
            for (side, key) in current.keys.enumerated() {
                let first=paths.indices.first(where:{PlotUnits.key(path:paths[$0],unit:units[$0])==key})
                let unit=first.map { units[$0] } ?? ""
                let title = unit.isEmpty ? first.map {PlotUnits.name(paths[$0],among:paths)} ?? "단위 미상" : unit
                let tint = first.map(signalColor) ?? .secondary
                label(title, at: CGPoint(x: side == 0 ? r.minX : r.maxX, y: 5),
                      anchor: side == 0 ? .topLeading : .topTrailing, color:tint)
            }
            let precision = range.upperBound - range.lowerBound < 20
            let tickWidth = CGFloat(RouteClock.timestamp(range.upperBound,precise:precision).count) * 6.1 + 12
            let count = min(10,max(1,Int(r.width / (tickWidth*1.6))))
            for i in 0...count {
                let t = range.lowerBound + Double(i) / Double(count) * (range.upperBound - range.lowerBound)
                let x = g.x(t, range: range)
                grid.move(to: CGPoint(x: x, y: r.minY)); grid.addLine(to: CGPoint(x: x, y: r.maxY))
                let tick = precision ? RouteClock.timestamp(t, precise: true) : plotTime(t)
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
            for line in current.lines {
                guard let auto = current.limits[line.key], let limits = manual[line.key] ?? current.limits[line.key] else { continue }
                let span = max(Double.leastNormalMagnitude,limits.upperBound - limits.lowerBound)
                let scale = (auto.upperBound - auto.lowerBound) / span
                let offset = (limits.upperBound - auto.upperBound) / span
                let xSpan = max(0.000001, range.upperBound - range.lowerBound)
                let transform = CGAffineTransform(a: r.width * (sourceRange.upperBound - sourceRange.lowerBound) / xSpan,
                    b: 0, c: 0, d: r.height * scale,
                    tx: r.minX + r.width * (sourceRange.lowerBound - range.lowerBound) / xSpan, ty: r.minY + r.height * offset)
                clipped.stroke(line.primary.applying(transform), with: .color(signalColor(line.index)),
                    style: StrokeStyle(lineWidth: paths[line.index] == selected ? 2 : 1.5, lineCap: .round, lineJoin: .round))
                if comparison {
                    clipped.stroke(line.comparison.applying(transform), with: .color(signalColor(line.index).opacity(0.65)),
                        style: StrokeStyle(lineWidth: 1.4, dash: [4, 4]))
                }
            }
        }
        .task(id: request) {
            guard !Task.isCancelled else {return}
            let key = request, source = drive, secondary = other
            let worker = Task.detached(priority: .userInitiated) { makePlotLines(source, comparing: secondary, request: key) }
            let output = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            result = output; rendered = key; reportLimits(output.limits)
        }
    }
}

private struct PlotInteraction: View {
    let clock: RouteClock
    let range: ClosedRange<Double>
    let interaction: String
    let dual: Bool
    let updateRange: (ClosedRange<Double>) -> Void
    @State private var initial: ClosedRange<Double>?
    @State private var start: Double?
    var body: some View {
        GeometryReader { geo in
            let g = PlotGeometry(geo.size, dual: dual)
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
        Text(value.map(PlotUnits.reading) ?? "—").monospacedDigit()
            .frame(minWidth:38,alignment:.trailing)
    }
}

private struct PlotHover: View {
    let clock: RouteClock
    var body:some View {
        if let t=clock.hover {
            Label(RouteClock.timestamp(t,precise:true),systemImage:"scope")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            if clock.cursor.pending { ProgressView().controlSize(.mini) }
            if let error=clock.cursor.error { Image(systemName:"exclamationmark.triangle").help(error) }
        }
    }
}

private struct PlotLegend: View {
    let clock: RouteClock
    let paths: [String]
    let selected: String
    let select: (String) -> Void
    let remove: ((String) -> Void)?
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(paths.enumerated()), id: \.offset) { index, path in
                    HStack(spacing: 3) {
                        Button { select(path) } label: {
                            HStack(spacing: 4) {
                                Circle().fill(signalColor(index)).frame(width: 8, height: 8)
                                Text(PlotUnits.name(path,among:paths))
                                    .fontWeight(path == selected ? .semibold : .regular)
                                PlotValueLabel(clock: clock, path: path)
                                Text(plotUnit(path, clock: clock)).foregroundStyle(.secondary)
                            }
                        }.buttonStyle(.plain).help(path)
                            .accessibilityLabel("신호 선택: \(path)")
                        if let remove {
                            Button { remove(path) } label: {
                                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                                    .frame(width:16,height:16).contentShape(Rectangle())
                            }.buttonStyle(.plain).foregroundStyle(.secondary)
                                .help("\(path) 제거")
                                .accessibilityLabel("신호 제거: \(path)")
                                .accessibilityIdentifier("plot.removeSignal")
                                .reviewControl("plot.removeSignal")
                        }
                    }
                    .font(.system(size: 11))
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .background(path == selected ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.07),
                                in: RoundedRectangle(cornerRadius: 5))
                }
            }
        }.frame(height: 25)
    }
}

struct SignalPlot: View {
    @Environment(\.displayScale) private var displayScale
    let clock: RouteClock
    let paths: [String]
    var addSignal: ((String) -> Void)? = nil
    var removeSignal: ((String) -> Void)? = nil
    @State private var linked = true
    @State private var localOverview = RouteOverview()
    private var overview: RouteOverview { linked ? clock.overview : localOverview }
    private func updateLocal() {
        guard !linked, let data = clock.drive, !data.partial, data.readyTimes else { return }
        localOverview.request(OverviewSelection(paths: Set(paths)), at: localRange, seed: data)
    }
    @State private var localRange: ClosedRange<Double> = 0...60
    @State private var localFollow = true
    @State private var subscription = UUID()
    @State private var automatic = true
    @State private var manual: [String: ClosedRange<Double>] = [:]
    @State private var autoLimits: [String: ClosedRange<Double>] = [:]
    @State private var interaction = "재생 위치"
    @State private var selection = ""
    @State private var showAnalysis = false
    @State private var showAxisSettings = false
    @State private var showPicker = false
    private var range: ClosedRange<Double> { linked ? clock.viewport : localRange }
    private var primary: String { paths.contains(selection) ? selection : (paths.first ?? "") }
    private var units: [String] { paths.map { plotUnit($0, clock: clock) } }
    private var primaryKey: String { PlotUnits.key(path: primary, unit: plotUnit(primary, clock: clock)) }
    private var follow: Bool { linked ? clock.followPlayhead : localFollow }
    private var dual: Bool {
        Set(zip(paths, units).map { PlotUnits.key(path: $0.0, unit: $0.1) }).count > 1
    }
    private func setFollow(_ value: Bool) {
        if linked { clock.followPlayhead = value }
        else {
            localFollow = value
            if value { localRange = RouteClock.following(localRange, time: clock.time, duration: clock.duration) }
        }
    }
    private func updateRange(_ proposed: ClosedRange<Double>) {
        let duration = max(0.1, clock.duration)
        let span = min(duration, max(min(1, duration), proposed.upperBound - proposed.lowerBound))
        let lower = min(max(0, proposed.lowerBound), duration - span)
        if linked { clock.viewport = lower...(lower + span) } else { localRange = lower...(lower + span) }
    }
    private func zoom(_ factor: Double) {
        let center = follow ? clock.time : (range.lowerBound + range.upperBound) / 2
        let half = (range.upperBound - range.lowerBound) * factor / 2
        updateRange((center - half)...(center + half))
    }
    private func scroll(dx:Double,dy:Double,magnifying:Bool,x:Double,width:Double) {
        let old = range
        let length = old.upperBound-old.lowerBound
        guard length>0, width>0, dx.isFinite,dy.isFinite else {return}
        if magnifying {
            let fraction = max(0,min(1,x/width))
            let pivot = old.lowerBound+length*fraction
            let span = min(clock.duration,max(min(1,clock.duration),length*exp(max(-4,min(4,dy*0.012)))))
            let start = pivot-span*fraction
            updateRange(start...(start+span))
        } else if dx != 0 && length<clock.duration {
            setFollow(false)
            let delta = -dx/width*length
            updateRange((old.lowerBound+delta)...(old.upperBound+delta))
        }
    }
    private func pan(_ direction: Double) {
        setFollow(false)
        let delta = (range.upperBound - range.lowerBound) * 0.5 * direction
        updateRange((range.lowerBound + delta)...(range.upperBound + delta))
    }
    private func manualBound(_ lower: Bool) -> Binding<Double> {
        let key = primaryKey
        return Binding {
            let r = manual[key] ?? autoLimits[key] ?? 0...1
            return lower ? r.lowerBound : r.upperBound
        } set: { value in
            guard value.isFinite else { return }
            let r = manual[key] ?? autoLimits[key] ?? 0...1
            if lower { manual[key] = min(value, r.upperBound - 0.000001)...r.upperBound }
            else { manual[key] = r.lowerBound...max(value, r.lowerBound + 0.000001) }
        }
    }
    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.height < 350 || geo.size.width < 380
            let width = PlotGeometry(geo.size, dual: dual).rect.width
            let budget = Int(min(8192, max(128, ceil(width * displayScale / 128) * 128)))
            VStack(alignment: .leading, spacing: compact ? 3 : 8) {
                HStack(spacing: 6) {
                    if addSignal != nil {
                        Button { showPicker = true } label: { Label("신호 추가", systemImage: "plus") }
                            .buttonStyle(.borderless).controlSize(.small).fixedSize()
                            .accessibilityIdentifier("plot.addSignal")
                            .reviewControl("plot.addSignal")
                            .popover(isPresented: $showPicker) {
                                SignalPicker(directory: clock.directory,included:Set(paths)) { path in
                                    addSignal?(path); selection = path; showPicker = false
                                }
                            }
                    }
                    if geo.size.width>=465 { PlotHover(clock:clock) }
                    Spacer(minLength: 0)
                    if overview.busy { ProgressView().controlSize(.mini).help("표시 범위의 주행 신호를 읽고 있습니다") }
                    if let problem = overview.problem {
                        Button {
                            if let drive=clock.drive {
                                if linked { overview.retry(seed:drive) } else { updateLocal() }
                            }
                        } label: { Image(systemName:"arrow.clockwise.circle").foregroundStyle(.orange) }
                            .buttonStyle(.plain).help(problem+" · 다시 읽기").accessibilityLabel("그래프 다시 읽기")
                    }
                    if geo.size.width >= 345 {
                        Button { zoom(0.5) } label: { Image(systemName:"plus.magnifyingglass") }
                            .buttonStyle(.borderless).disabled(range.upperBound-range.lowerBound<=1)
                            .help("시간축 확대").accessibilityLabel("시간축 확대")
                        Button { zoom(2) } label: { Image(systemName:"minus.magnifyingglass") }
                            .buttonStyle(.borderless).disabled(range.upperBound-range.lowerBound>=clock.duration)
                            .help("시간축 축소").accessibilityLabel("시간축 축소")
                    }
                    Button { setFollow(!follow) } label: {
                        HStack(spacing:4) {
                            Image(systemName:follow ? "location.fill":"location")
                            if geo.size.width >= 435 {Text("따라가기").font(.caption)}
                        }.foregroundStyle(follow ? Color.accentColor : Color.secondary)
                    }.buttonStyle(.borderless)
                        .help(follow ? "재생 위치 추적 중" : "재생 위치 추적")
                        .accessibilityLabel("재생 위치 추적")
                        .accessibilityValue(follow ? "켜짐" : "꺼짐")
                        .accessibilityIdentifier("plot.followPlayhead")
                        .reviewControl("plot.followPlayhead")
                    Button { showAnalysis = true } label: { Image(systemName: "waveform.path.ecg") }
                        .buttonStyle(.borderless).help("통계 · 스펙트럼 · 상관 분석")
                        .disabled(primary.isEmpty)
                    Menu {
                        Button("확대") { zoom(0.5) }
                        Button("축소") { zoom(2) }
                        Button("이전 구간") { pan(-1) }
                        Button("다음 구간") { pan(1) }
                        Button("시간축 초기화") { setFollow(true); updateRange(0...max(0.1, clock.duration)) }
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
                    if !automatic && !primary.isEmpty {
                        Button { showAxisSettings.toggle() } label: { Image(systemName: "arrow.up.and.down") }
                            .buttonStyle(.plain)
                            .popover(isPresented: $showAxisSettings) {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Y축 범위 · \(plotUnit(primary, clock: clock))").font(.headline)
                                    TextField("최소", value: manualBound(true), format: .number)
                                    TextField("최대", value: manualBound(false), format: .number)
                                }.padding(12).frame(width: 190)
                            }
                    }
                }
                if !paths.isEmpty {
                    PlotLegend(clock: clock, paths: paths, selected: primary, select: { selection = $0 }, remove: removeSignal)
                }
                if Set(zip(paths, units).map { PlotUnits.key(path: $0.0, unit: $0.1) }).count > 2 {
                    Text("최대 두 단위를 표시합니다. 범례에서 신호를 선택하면 해당 축을 볼 수 있습니다.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                ZStack {
                    if !paths.isEmpty {
                    PlotDrawing(drive: overview.primary ?? clock.drive, other: overview.secondary ?? clock.drive?.comparison,
                                paths: paths, units: units, selected: primary, range: range, comparison: clock.comparison,
                                analysis: clock.analysis, manual: automatic ? [:] : manual, pixels: budget, dual: dual,
                                reportLimits: { limits in
                                    autoLimits = limits
                                    if !automatic { manual.merge(limits) { old, _ in old } }
                                })
                    PlotInteraction(clock: clock, range: range, interaction: interaction, dual: dual) { proposed in
                        setFollow(false); updateRange(proposed)
                    }
                    }
                    if paths.isEmpty {
                        Button("신호를 추가해 그래프를 표시하세요"){ showPicker=true }
                            .buttonStyle(.borderless).font(.callout)
                    } else if autoLimits.isEmpty && !overview.busy && clock.drive != nil {
                        Text("이 구간에 표시할 값 없음").font(.caption).foregroundStyle(.secondary)
                            .allowsHitTesting(false)
                    }
                }
                .frame(maxWidth:.infinity)
                .background(TimelineScrollInput { dx,dy,command,x in
                    scroll(dx:dx,dy:dy,magnifying:command,x:x-Double(geo.size.width-width)/2,width:width)
                })
                .frame(minHeight: compact ? 50 : 165, maxHeight: .infinity)
                    .accessibilityLabel("신호 그래프")
            }
        }
        .onAppear {
            clock.subscribe(subscription) { time in
                guard !linked, localFollow else { return }
                let next = RouteClock.following(localRange, time: time, duration: clock.duration, playing: clock.playing)
                if next != localRange { localRange = next }
            }
            updateLocal()
        }
        .onChange(of: linked) { old, new in
            if old && !new { localRange = clock.viewport; localFollow = clock.followPlayhead }
            if !old && new { localOverview.reset() }
            updateLocal()
        }
        .onChange(of: localRange) { _, _ in updateLocal() }
        .onChange(of: paths) { _, _ in
            if !paths.contains(selection) {selection=paths.first ?? ""}
            updateLocal()
        }
        .onChange(of: clock.drive.map(ObjectIdentifier.init)) { _, _ in if !linked { updateLocal() } }
        .onChange(of: automatic) { _, enabled in
            if !enabled { manual.merge(autoLimits) { old, _ in old } }
        }
        .onDisappear { clock.unsubscribe(subscription); localOverview.reset() }
        .sheet(isPresented: $showAnalysis) { AnalysisPanel(clock: clock, initialPath: primary) }
    }
}
