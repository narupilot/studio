import SwiftUI
import UniformTypeIdentifiers

private enum TimelineInk {
    static let blue = Color(red: 0.20, green: 0.51, blue: 0.96)
    static let teal = Color(red: 0.08, green: 0.66, blue: 0.59)
    static let amber = Color(red: 0.90, green: 0.59, blue: 0.17)
    static let violet = Color(red: 0.60, green: 0.43, blue: 0.88)
    static let line = Color.primary.opacity(0.13)
    static func color(_ kind: RouteRangeKind) -> Color {
        switch kind {
        case .analysis: return blue
        case .output: return teal
        case .loop: return amber
        }
    }
    static func color(_ track: RouteTrack) -> Color {
        switch track {
        case .video: return blue
        case .speed: return teal
        case .position: return violet
        case .motion: return amber
        }
    }
}

struct RouteTimeline: View {
    @Bindable var clock: RouteClock
    var studio: Bool
    @State private var height: Double
    @AppStorage("workbench.expandedTimeline") private var benchExpanded=false
    @AppStorage("studio.expandedTimeline") private var studioExpanded=false
    private var expanded:Bool {studio ? studioExpanded:benchExpanded}
    @State private var editingMarker: RouteMarker?
    @State private var resizeOrigin: Double?
    @State private var draggedTrack: RouteTrack?
    private let labelWidth: CGFloat = 122

    init(clock: RouteClock, studio: Bool) {
        self.clock = clock
        self.studio = studio
        _height = State(initialValue: studio ? 220 : 180)
    }

    private var visibleRanges: [RouteRangeKind] {
        studio ? [.output,.analysis,.loop] : [.analysis,.loop,.output]
    }

    var body: some View {
        VStack(spacing: 0) {
            if expanded {resizeHandle}
            toolbar
            if expanded {
                Divider()
                ScrollView(.vertical) {
            HStack(alignment: .top, spacing: 0) {
                VStack(spacing: 0) {
                    Text("타임라인")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: labelWidth, height: 29, alignment: .leading)
                        .padding(.leading, 9)
                    Divider()
                    ForEach(visibleRanges, id: \.self) { kind in
                        rangeLabel(kind)
                        Divider()
                    }
                    ForEach(clock.tracks) { track in
                        trackLabel(track)
                        Divider()
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: labelWidth + 9)
                Rectangle().fill(TimelineInk.line).frame(width: 1)
                GeometryReader { geo in
                    let axis = TimeAxis(range: clock.viewport, width: geo.size.width)
                    VStack(spacing: 0) {
                        ruler(axis, width: geo.size.width)
                        Divider()
                        ForEach(visibleRanges, id: \.self) { kind in
                            RangeTimelineLane(clock: clock, kind: kind, axis: axis)
                            Divider()
                        }
                        ForEach(clock.tracks) { track in
                            TrackTimelineLane(clock: clock, track: track, axis: axis)
                            Divider()
                        }
                        Spacer(minLength: 0)
                    }
                    .background(TimelineScrollInput { dx, dy, command, x in
                        if command {
                            clock.zoom(exp(-dy * 0.012), anchor: axis.time(x))
                        } else {
                            let delta = abs(dx) > 0.1 ? dx : dy
                            clock.pan(-delta / max(1, axis.width) * (axis.range.upperBound - axis.range.lowerBound))
                        }
                    })
                }
            }
            .frame(height: contentHeight)
            }
                .frame(height: height)
            } else {
                GeometryReader { geo in
                    let axis=TimeAxis(range:clock.viewport,width:geo.size.width)
                    ruler(axis,width:geo.size.width)
                        .overlay(alignment:.bottom) {ProgressLine(clock:clock,axis:axis).allowsHitTesting(false)}
                        .background(TimelineScrollInput { dx,dy,command,x in
                            if command {clock.zoom(exp(-dy*0.012),anchor:axis.time(x))}
                            else {clock.pan(-(abs(dx)>0.1 ? dx:dy)/max(1,axis.width)*(axis.range.upperBound-axis.range.lowerBound))}
                        })
                        .accessibilityElement()
                        .accessibilityLabel("주행 위치")
                        .accessibilityAdjustableAction { direction in
                            clock.step(direction == .increment ? 1 : -1)
                        }
                }.frame(height:30).padding(.horizontal,12).padding(.bottom,7)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        #if DEBUG
        .onAppear{LoadMetrics.signpost("transport")}
        #endif
        .onChange(of:expanded,initial:true){_,value in clock.tracksExpanded=value}
        .sheet(item: $editingMarker) { marker in
            TimelineMarkerEditor(clock: clock, marker: marker)
        }
    }

    private var resizeHandle: some View {
        HStack {
            Spacer()
            Capsule().fill(Color.secondary.opacity(0.45)).frame(width: 34, height: 3)
            Spacer()
        }
        .frame(height: 10)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                if resizeOrigin == nil { resizeOrigin = height }
                height = min(300, max(130, (resizeOrigin ?? height) - value.translation.height))
            }
            .onEnded { _ in resizeOrigin = nil })
        .help("드래그하여 타임라인 높이 조절")
    }

    private var contentHeight: CGFloat {
        30 + CGFloat(visibleRanges.count * 29) + clock.tracks.reduce(0) { $0 + (clock.collapsedTracks.contains($1) ? 20 : 32) }
    }

    private var toolbar: some View {
        PlaybackControls(clock: clock, expanded: expanded) {
            if studio { studioExpanded.toggle() } else { benchExpanded.toggle() }
        } edit: { editingMarker = $0 }
        .frame(height: 37)
    }

    private func rangeLabel(_ kind: RouteRangeKind) -> some View {
        HStack(spacing: 7) {
            Circle().fill(TimelineInk.color(kind)).frame(width: 7, height: 7)
            Text(kind.title).font(.system(size: 11, weight: .medium))
            Spacer(minLength: 0)
            Menu {
                ForEach(RouteRangeKind.allCases.filter { $0 != kind }, id: \.self) { other in
                    Button("\(other.title) 구간 복사") { clock.copyRange(from: other, to: kind) }
                        .disabled(clock.range(other) == nil)
                }
                Button("구간 맞춤") { clock.fitSelection(kind) }
                if kind == .loop { Button("반복 해제") { clock.setRange(.loop, nil) } }
            } label: { Image(systemName: "ellipsis") }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
    }

    private func trackLabel(_ track: RouteTrack) -> some View {
        HStack(spacing: 5) {
            Button {
                if clock.collapsedTracks.contains(track) { clock.collapsedTracks.remove(track) }
                else { clock.collapsedTracks.insert(track) }
            } label: {
                Image(systemName: clock.collapsedTracks.contains(track) ? "chevron.right" : "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            Image(systemName: track.symbol)
                .font(.system(size: 11))
                .foregroundStyle(TimelineInk.color(track))
            Text(track.title).font(.system(size: 11, weight: .medium)).lineLimit(1)
            Spacer(minLength: 0)
            Button {
                if clock.hiddenTracks.contains(track) { clock.hiddenTracks.remove(track) }
                else { clock.hiddenTracks.insert(track) }
            } label: {
                Image(systemName: clock.hiddenTracks.contains(track) ? "eye.slash" : "eye")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 7)
        .frame(height: clock.collapsedTracks.contains(track) ? 19 : 31)
        .contentShape(Rectangle())
        .onDrag {
            draggedTrack = track
            return NSItemProvider(object: track.rawValue as NSString)
        }
        .onDrop(of: [.text], isTargeted: nil) { _ in
            guard let from = draggedTrack, let index = clock.tracks.firstIndex(of: track) else { return false }
            clock.reorder(from, to: index)
            draggedTrack = nil
            return true
        }
        .contextMenu {
            Button("위로 이동") {
                if let i = clock.tracks.firstIndex(of: track), i > 0 { clock.reorder(track, to: i - 1) }
            }
            Button("아래로 이동") {
                if let i = clock.tracks.firstIndex(of: track), i + 1 < clock.tracks.count { clock.reorder(track, to: i + 1) }
            }
        }
    }

    private func ruler(_ axis: TimeAxis, width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            Color.primary.opacity(0.025)
            Canvas { context, size in
                let span = axis.range.upperBound - axis.range.lowerBound
                let steps: [Double] = [0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800]
                let digits=RouteClock.timestamp(axis.range.upperBound,precise:true).count
                let spacing=max(65,CGFloat(digits)*6+18)
                let major = steps.first { $0 >= span * spacing / max(1, size.width) } ?? 1800
                var lastLabelX = -CGFloat.infinity
                let minor = major / 5
                guard minor > 0 else { return }
                var tick = ceil(axis.range.lowerBound / minor) * minor
                var count = 0
                while tick <= axis.range.upperBound + 0.00001 && count < 4000 {
                    let x = axis.x(tick)
                    let isMajor = abs(tick / major - (tick / major).rounded()) < 0.001
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: isMajor ? 20 : 25))
                    line.addLine(to: CGPoint(x: x, y: 29))
                    context.stroke(line, with: .color(.secondary.opacity(isMajor ? 0.65 : 0.28)), lineWidth: 1)
                    if isMajor {
                        let label = major < 1 ? RouteClock.timestamp(tick, precise: true) : RouteClock.timestamp(tick)
                        let margin=CGFloat(label.count)*3+2
                        let center=min(size.width-margin,max(margin,x))
                        if center-lastLabelX >= margin*2 + 4 {
                            context.draw(Text(label).font(.system(size: 9, design: .monospaced)).foregroundColor(.secondary),
                                         at: CGPoint(x:center,y:10))
                            lastLabelX=center
                        }
                    }
                    tick += minor
                    count += 1
                }
            }
            Color.clear
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("routeRuler"))
                    .onChanged { value in clock.seek(axis.time(value.location.x)) })
            ForEach(clock.markers) { marker in
                if axis.range.contains(marker.time) {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(TimelineInk.violet)
                        .position(x: axis.x(marker.time), y: 20)
                        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("routeRuler"))
                            .onChanged { clock.moveMarker(marker.id, to: axis.time($0.location.x)) })
                        .simultaneousGesture(TapGesture(count: 2).onEnded { editingMarker = marker })
                        .help("\(marker.title) · \(RouteClock.timestamp(marker.time, precise: true))")
                        .contextMenu {
                            Button("마커 편집") { editingMarker = marker }
                            Button("마커로 이동") { clock.seek(marker.time) }
                            Button("마커 삭제", role: .destructive) { clock.deleteMarker(marker.id) }
                        }
                }
            }
            TimelineCursor(clock: clock, axis: axis)
        }
        .coordinateSpace(name: "routeRuler")
        .frame(height: 29)
        .onContinuousHover { phase in
            switch phase {
            case .active(let point): clock.hover = min(clock.duration, max(0, axis.time(point.x)))
            case .ended: clock.hover = nil
            }
        }
    }
}

private struct TimelineCursor: View {
    let clock: RouteClock
    let axis: TimeAxis
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                if let hover = clock.hover, axis.range.contains(hover) {
                    Rectangle().fill(Color.secondary.opacity(0.6))
                        .frame(width: 1, height: geo.size.height)
                        .offset(x: axis.x(hover))
                }
                Playhead(clock:clock,range:axis.range,style:.track)
                    .frame(width:geo.size.width,height:geo.size.height)
            }
        }
        .allowsHitTesting(false)
    }
}

private struct RangeTimelineLane: View {
    let clock: RouteClock
    let kind: RouteRangeKind
    let axis: TimeAxis
    @State private var dragRange: ClosedRange<Double>?

    private func shift(_ original: ClosedRange<Double>, by delta: Double) {
        let length = original.upperBound - original.lowerBound
        let start = min(max(0, original.lowerBound + delta), max(0, clock.duration - length))
        clock.setRange(kind, start...(start + length))
    }

    private func handle(_ lower: Bool, _ range: ClosedRange<Double>) -> some View {
        let position = axis.x(lower ? range.lowerBound : range.upperBound)
        return RoundedRectangle(cornerRadius: 2)
            .fill(TimelineInk.color(kind))
            .frame(width: 7, height: 20)
            .overlay {
                Capsule().fill(.white.opacity(0.8)).frame(width: 1, height: 8)
            }
            .position(x: position, y: 14)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if dragRange == nil { dragRange = range }
                    guard let original = dragRange else { return }
                    let delta = axis.time(value.translation.width) - axis.time(0)
                    if lower {
                        let start = max(0, min(original.upperBound, original.lowerBound + delta))
                        clock.setRange(kind, start...original.upperBound)
                    } else {
                        let end = min(clock.duration, max(original.lowerBound, original.upperBound + delta))
                        clock.setRange(kind, original.lowerBound...end)
                    }
                }
                .onEnded { _ in dragRange = nil })
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.primary.opacity(0.025)
            TimelineGrid(axis: axis)
            if let range = clock.range(kind) {
                let left = max(0, axis.x(range.lowerBound))
                let right = min(axis.width, axis.x(range.upperBound))
                if right >= left {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(TimelineInk.color(kind).opacity(0.24))
                        .overlay { RoundedRectangle(cornerRadius: 3).stroke(TimelineInk.color(kind).opacity(0.8), lineWidth: 1) }
                        .frame(width: max(1, right - left), height: 17)
                        .position(x: (left + right) / 2, y: 14)
                        .gesture(DragGesture(minimumDistance: 2)
                            .onChanged { value in
                                if dragRange == nil { dragRange = range }
                                if let original = dragRange {
                                    shift(original, by: axis.time(value.translation.width) - axis.time(0))
                                }
                            }
                            .onEnded { _ in dragRange = nil })
                }
                if axis.range.contains(range.lowerBound) { handle(true, range) }
                if axis.range.contains(range.upperBound) { handle(false, range) }
            } else {
                HStack {
                    Text("클릭하여 반복 구간 만들기")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                .padding(.leading, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { value in
                    let start = min(clock.duration, max(0, axis.time(value.location.x)))
                    clock.setRange(kind, start...min(clock.duration, start + 10))
                })
            }
            TimelineCursor(clock: clock, axis: axis)
        }
        .frame(height: 28)
        .clipped()
        .onContinuousHover { phase in
            switch phase {
            case .active(let p): clock.hover = min(clock.duration, max(0, axis.time(p.x)))
            case .ended: clock.hover = nil
            }
        }
    }
}

private struct TimelineGrid: View {
    let axis: TimeAxis
    var body: some View {
        Canvas { context, size in
            let span = axis.range.upperBound - axis.range.lowerBound
            guard span > 0 else { return }
            let steps: [Double] = [0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800]
            let step = steps.first { $0 >= span * 65 / max(1, size.width) } ?? 1800
            var t = ceil(axis.range.lowerBound / step) * step
            var n = 0
            while t <= axis.range.upperBound && n < 4000 {
                var p = Path()
                p.move(to: CGPoint(x: axis.x(t), y: 0))
                p.addLine(to: CGPoint(x: axis.x(t), y: size.height))
                context.stroke(p, with: .color(.primary.opacity(0.07)), lineWidth: 1)
                t += step
                n += 1
            }
        }
        .allowsHitTesting(false)
    }
}

private struct TrackTimelineLane: View {
    let clock: RouteClock
    let track: RouteTrack
    let axis: TimeAxis
    var body: some View {
        let collapsed = clock.collapsedTracks.contains(track)
        let hidden = clock.hiddenTracks.contains(track)
        ZStack(alignment: .topLeading) {
            Color.primary.opacity(0.018)
            TimelineGrid(axis: axis)
            if !hidden && !collapsed && !(track == .video && clock.videoIssue != nil) {
                if track == .position,let trace=clock.trace.value {
                    Canvas {ctx,size in
                        for span in trace.measured.coverage where span.overlaps(axis.range) {
                            let x=max(0,axis.x(span.lowerBound))
                            let end=min(size.width,axis.x(span.upperBound))
                            ctx.fill(Path(CGRect(x:x,y:6,width:max(1,end-x),height:max(1,size.height-12))),
                                with:.color(TimelineInk.color(track)))
                        }
                    }.accessibilityLabel("유효한 GPS 위치 기록")
                } else if let drive=track == .position ? clock.drive:clock.displayData {
                    RealTrack(drive:drive,track:track,axis:axis,color:TimelineInk.color(track))
                }
                #if DEBUG
                if clock.displayData == nil {
                Canvas { context, size in
                    let color = TimelineInk.color(track)
                    let height = size.height
                    let span = axis.range.upperBound - axis.range.lowerBound
                    guard span > 0, size.width > 0 else { return }
                    if track == .speed || track == .motion {
                        var path = Path()
                        var drawing = false
                        let samples = max(2, Int(size.width))
                        for i in 0...samples {
                            let x = Double(i) / Double(samples) * size.width
                            let t = axis.time(x)
                            // Use the same telemetry samples as the signal plot.
                            let value = sample(track == .speed ? "carState.vEgo" : "carState.aEgo", at: t)
                            guard let value else {
                                drawing = false
                                continue
                            }
                            let wave = track == .speed
                                ? max(0, min(1, (value - 40) / 45))
                                : max(0, min(1, (value + 1.5) / 3))
                            let point = CGPoint(x: x, y: height - 3 - wave * (height - 6))
                            if drawing { path.addLine(to: point) } else { path.move(to: point); drawing = true }
                        }
                        context.stroke(path, with: .color(color.opacity(0.95)), lineWidth: 1.4)
                        if track == .speed {
                            let l = max(0, axis.x(RouteClock.speedGap.lowerBound))
                            let r = min(size.width, axis.x(RouteClock.speedGap.upperBound))
                            if r > l {
                                let gap = CGRect(x: l, y: 3, width: r - l, height: height - 6)
                                context.fill(Path(gap), with: .color(.orange.opacity(0.17)))
                                if r - l > 58 {
                                    context.draw(Text("데이터 공백").font(.system(size: 9)).foregroundColor(.orange),
                                                 at: CGPoint(x: (l + r) / 2, y: height / 2))
                                }
                            }
                        }
                    } else {
                        let segment = 120.0
                        let first = max(0, Int(floor(axis.range.lowerBound / segment)))
                        let last = max(first, Int(ceil(axis.range.upperBound / segment)))
                        for i in first...last {
                            let start = Double(i) * segment
                            let end = min(clock.duration, start + segment)
                            let l = max(0, axis.x(start)) + 1
                            let r = min(size.width, axis.x(end)) - 1
                            if r > l {
                                let rect = CGRect(x: l, y: 5, width: r - l, height: height - 10)
                                let shape = Path(roundedRect: rect, cornerRadius: 3)
                                context.fill(shape, with: .color(color.opacity(0.23)))
                                context.stroke(shape, with: .color(color.opacity(0.55)), lineWidth: 1)
                                if r - l > 44 {
                                    context.draw(Text(track == .video ? "CAM \(String(format: "%02d", i + 1))" : "GPS \(String(format: "%02d", i + 1))")
                                        .font(.system(size: 9, weight: .medium, design: .monospaced)).foregroundColor(color),
                                        at: CGPoint(x: l + 22, y: height / 2))
                                }
                            }
                        }
                    }
                    // Segment boundaries are shared by all tracks.
                    let first = max(1, Int(ceil(axis.range.lowerBound / 120)))
                    let last = Int(floor(axis.range.upperBound / 120))
                    if last >= first {
                        for i in first...last {
                            let x = axis.x(Double(i) * 120)
                            var p = Path()
                            p.move(to: CGPoint(x: x, y: 0))
                            p.addLine(to: CGPoint(x: x, y: height))
                            context.stroke(p, with: .color(.secondary.opacity(0.5)),
                                           style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                        }
                    }
                }
                }
                #endif
            }
            if !hidden && !collapsed {
                if track == .video, let issue = clock.videoIssue {
                    coverageNotice(issue, symbol: "exclamationmark.triangle")
                } else if track == .position && !(clock.trace.value?.hasGPS ?? !clock.gpsMissing) {
                    if clock.trace.busy {coverageNotice("GPS 확인 중",symbol:"clock")}
                    else {coverageNotice("유효한 GPS 위치 없음",symbol:"location.slash")}
                }
            }
            Color.clear
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { clock.seek(axis.time($0.location.x)) })
            TimelineCursor(clock: clock, axis: axis)
        }
        .frame(height: collapsed ? 19 : 31)
        .clipped()
        .onContinuousHover { phase in
            switch phase {
            case .active(let p): clock.hover = min(clock.duration, max(0, axis.time(p.x)))
            case .ended: clock.hover = nil
            }
        }
    }
    private func coverageNotice(_ text: String, symbol: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
            Text(text).lineLimit(1)
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(.orange)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
        .padding(.leading, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .allowsHitTesting(false)
    }
}

/// Receives trackpad pan and command-scroll / pinch zoom within the timeline.
struct TimelineScrollInput: NSViewRepresentable {
    var onScroll: (Double, Double, Bool, Double) -> Void
    func makeNSView(context: Context) -> ScrollMonitorView {
        let view = ScrollMonitorView()
        view.onScroll = onScroll
        return view
    }
    func updateNSView(_ view: ScrollMonitorView, context: Context) { view.onScroll = onScroll }
    static func dismantleNSView(_ view: ScrollMonitorView, coordinator: ()) { view.stop() }
}

final class ScrollMonitorView: NSView {
    var onScroll: ((Double, Double, Bool, Double) -> Void)?
    private var monitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] event in
            guard let self, let window = self.window, event.window === window, !self.isHiddenOrHasHiddenAncestor else { return event }
            let point = self.convert(event.locationInWindow, from: nil)
            guard self.bounds.contains(point) else { return event }
            if event.type == .magnify {
                self.onScroll?(0, -Double(event.magnification) / 0.012, true, point.x)
                return nil
            }
            let command = event.modifierFlags.contains(.command)
            let dx = Double(event.scrollingDeltaX)
            let dy = Double(event.scrollingDeltaY)
            guard command || abs(dx) > abs(dy) else { return event }
            self.onScroll?(dx, dy, command, point.x)
            return nil
        }
    }
    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
    }
}

private struct TimelineMarkerEditor: View {
    let clock: RouteClock
    let marker: RouteMarker
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var seconds: Double

    init(clock: RouteClock, marker: RouteMarker) {
        self.clock = clock
        self.marker = marker
        _title = State(initialValue: marker.title)
        _seconds = State(initialValue: marker.time)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("마커 편집").font(.headline)
            TextField("이름", text: $title)
            HStack {
                Text("시간 (초)")
                Spacer()
                TextField("초", value: $seconds, format: .number.precision(.fractionLength(0...3)))
                    .frame(width: 100)
            }
            HStack {
                Button("삭제", role: .destructive) {
                    clock.deleteMarker(marker.id)
                    dismiss()
                }
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("저장") {
                    clock.renameMarker(marker.id, to: title)
                    clock.moveMarker(marker.id, to: seconds)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 300)
    }
}

private struct ProgressLine:View {
    let clock:RouteClock
    let axis:TimeAxis
    var body:some View {
        Rectangle().fill(Color.secondary.opacity(0.22))
            .overlay {Playhead(clock:clock,range:axis.range,style:.progress)}
            .frame(height:3)
    }
}
