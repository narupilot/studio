import SwiftUI
import AppKit

private func studioTint(_ name: String) -> Color {
    switch name {
    case "흰색": return .white
    case "주황": return .orange
    case "파랑": return .blue
    case "분홍": return .pink
    default: return Color(red: 0.25, green: 0.95, blue: 0.79)
    }
}

struct StudioCanvas: View {
    @Bindable var model: StudioModel
    var clock: RouteClock
    @State private var originals: [StudioItem] = []
    @State private var marquee: CGRect?
    @State private var initialSelection: Set<UUID> = []
    @State private var initialZoom:Double?
    @State private var initialPan: CGSize?
    @FocusState private var focused: Bool
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { outer in
            VStack(spacing: 0) {
                if !model.clean {
                    let fit = min(outer.size.width / 1920, max(0, outer.size.height - 44) / 1080)
                    canvasControls(fit: fit)
                        .frame(height: 44)
                        .frame(maxWidth: .infinity)
                        .background(Color(nsColor:.windowBackgroundColor))
                }
                GeometryReader { geo in
                    let fit = min(geo.size.width / 1920, geo.size.height / 1080)
                    let transform=CanvasTransform(viewport:geo.size,backing:displayScale,
                            zoom:model.clean || model.fitMode ? nil : model.zoom,
                            pan:model.clean ? .zero : model.pan)
                    let scale=transform.scale
                    let origin=transform.origin
                    let center=transform.center
                    ZStack {
                        (model.clean ? Color.black : Color(red: 0.055, green: 0.07, blue: 0.09))
                            .contentShape(Rectangle())
                        ZStack(alignment: .topLeading) {
                            SyntheticCamera(clock: clock, source: "Road")
                                .frame(width: 1920, height: 1080)
                                .clipped()
                            Color.clear.contentShape(Rectangle())
                                .onTapGesture {
                                    if !model.clean && !model.toolPan && !NSEvent.modifierFlags.contains(.shift) { model.selection = [] }
                                }
                                .gesture(marqueeGesture(scale: scale, origin: origin))
                            ForEach(model.items.filter(\.visible)) { item in
                                itemView(item, scale: scale, origin: origin)
                            }
                            if !model.clean {
                                canvasGuides(scale: scale)
                                if let marquee {
                                    Rectangle().fill(Color.cyan.opacity(0.12))
                                        .overlay(Rectangle().stroke(Color.cyan, lineWidth: 1/scale))
                                        .frame(width: marquee.width, height: marquee.height)
                                        .position(x: marquee.midX, y: marquee.midY)
                                        .allowsHitTesting(false)
                                }
                            }
                        }
                        .frame(width: 1920, height: 1080)
                        .clipped()
                        .scaleEffect(scale)
                        .position(center)
                    }
                    .coordinateSpace(name: "studioViewport")
                    .simultaneousGesture(panGesture)
                    .simultaneousGesture(MagnifyGesture().onChanged { v in
                        guard !model.clean else {return}
                        if initialZoom == nil { initialZoom=model.fitMode ? fit*displayScale : model.zoom }
                        model.zoom=min(8,max(0.05,(initialZoom ?? 1)*v.magnification))
                        model.fitMode=false
                    }.onEnded { _ in initialZoom=nil })
                    .clipped()
                    .focusable()
                    .focused($focused)
                    .onTapGesture { focused = true }
                    .onKeyPress { press in
                        guard !model.clean else { return .ignored }
                        let flags = NSEvent.modifierFlags
                        let step = flags.contains(.shift) ? 10.0 : (flags.contains(.option) ? 0.1 : 1.0)
                        switch press.key {
                        case .leftArrow: model.nudge(dx: -step, dy: 0)
                        case .rightArrow: model.nudge(dx: step, dy: 0)
                        case .upArrow: model.nudge(dx: 0, dy: -step)
                        case .downArrow: model.nudge(dx: 0, dy: step)
                        case .delete, .deleteForward: model.deleteSelection()
                        case .escape: model.selection = []
                        default: return .ignored
                        }
                        return .handled
                    }
                }
            }
        }
        .ignoresSafeArea(model.clean ? .all : [])
    }

    private func canvasControls(fit: Double) -> some View {
        let current = model.fitMode ? fit * max(1, displayScale) : model.zoom
        return GlassEffectContainer(spacing: 8) {
            HStack(spacing: 6) {
                Button { model.toolPan.toggle() } label: {
                    Image(systemName: "hand.draw")
                }.tint(model.toolPan ? .cyan : nil).help("캔버스 이동")
                Menu {
                    Button("화면 맞춤") { model.fitMode = true; model.pan = .zero }
                    ForEach([0.25, 0.5, 1.0, 1.5, 2, 3, 4], id: \.self) { zoom in
                        Button("\(Int(zoom*100))%") { model.zoom = zoom; model.fitMode = false }
                    }
                } label: {
                    Text(model.fitMode ? "맞춤 · \(Int((current*100).rounded()))%" : "\(Int((current*100).rounded()))%").monospacedDigit()
                }.menuStyle(.button)
                Button { model.zoom = max(0.05, current / 1.25); model.fitMode = false } label: { Image(systemName: "minus.magnifyingglass") }.help("축소")
                Button { model.zoom = min(8, current * 1.25); model.fitMode = false } label: { Image(systemName: "plus.magnifyingglass") }.help("확대")
                Button { model.grid.toggle() } label: { Image(systemName: "grid") }.tint(model.grid ? .accentColor : nil).help("격자")
                Button { model.snapping.toggle() } label: { Image(systemName: "scope") }.tint(model.snapping ? .cyan : nil).help("스냅")
                Button { model.safeArea.toggle() } label: { Image(systemName: "rectangle.inset.filled") }.tint(model.safeArea ? .cyan : nil).help("안전 영역")
                Button { model.guides.toggle() } label: { Image(systemName: "ruler") }.tint(model.guides ? .cyan : nil).help("가이드")
            }
            .buttonStyle(.glass)
            .controlSize(.small)
        }
    }

    private var panGesture: some Gesture {
        DragGesture(coordinateSpace: .named("studioViewport"))
            .onChanged { value in
                guard model.toolPan && !model.clean else { return }
                if initialPan == nil { initialPan = model.pan }
                let p = initialPan ?? .zero
                model.pan = CGSize(width: p.width + value.translation.width, height: p.height + value.translation.height)
            }
            .onEnded { _ in initialPan = nil }
    }

    private func canvasPoint(_ point: CGPoint, scale: Double, origin: CGPoint) -> CGPoint {
        CanvasTransform.document(point,origin:origin,scale:scale)
    }

    private func marqueeGesture(scale: Double, origin: CGPoint) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named("studioViewport"))
            .onChanged { value in
                if model.toolPan { return }
                guard !model.clean else { return }
                if marquee == nil {
                    initialSelection = NSEvent.modifierFlags.contains(.shift) ? model.selection : []
                }
                let a = canvasPoint(value.startLocation, scale: scale, origin: origin)
                let b = canvasPoint(value.location, scale: scale, origin: origin)
                let rect = CGRect(x: min(a.x,b.x), y: min(a.y,b.y), width: abs(a.x-b.x), height: abs(a.y-b.y))
                marquee = rect
                let hit = Set(model.items.filter { $0.visible && !$0.locked && $0.visualBounds.intersects(rect) }.map(\.id))
                model.selection = initialSelection.union(hit)
            }
            .onEnded { value in
                if !model.clean && !model.toolPan && marquee == nil && !NSEvent.modifierFlags.contains(.shift) {
                    model.selection = []
                }
                marquee = nil
            }
    }

    @ViewBuilder private func itemView(_ item: StudioItem, scale: Double, origin: CGPoint) -> some View {
        let selected = model.selection.contains(item.id) && !model.clean
        ZStack {
            signalView(item)
                .opacity(item.opacity)
                .frame(width: item.width, height: item.height)
                .contentShape(Rectangle())
                .onTapGesture {
                    guard !model.clean && !model.toolPan else { return }
                    focused = true
                    model.select(item.id, extend: NSEvent.modifierFlags.contains(.shift))
                }
                .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("studioViewport"))
                    .onChanged { value in
                        guard !model.clean, !model.toolPan, !item.locked else { return }
                        if originals.isEmpty {
                            model.select(item.id, extend: NSEvent.modifierFlags.contains(.shift), preserve: true)
                            originals = model.items
                            model.beginGesture()
                        }
                        model.moveFrom(originals, delta: CGPoint(x: value.translation.width/scale, y: value.translation.height/scale), scale: scale)
                    }
                    .onEnded { _ in
                        if !originals.isEmpty { model.endGesture(); originals = [] }
                    })
            if selected {
                Rectangle().strokeBorder(Color.cyan, lineWidth: 1.5/scale)
                    .allowsHitTesting(false)
                ForEach(0..<8) { handle in
                    let positions: [(Double,Double)] = [(0,0),(0.5,0),(1,0),(1,0.5),(1,1),(0.5,1),(0,1),(0,0.5)]
                    let p = positions[handle]
                    Circle().fill(.white).overlay(Circle().strokeBorder(.cyan, lineWidth: 1/scale))
                        .frame(width: 9/scale, height: 9/scale)
                        .frame(width: 20/scale, height: 20/scale)
                        .contentShape(Rectangle())
                        .highPriorityGesture(transformGesture(item: item, handle: handle, scale: scale, origin: origin))
                        .position(x: item.width*p.0, y: item.height*p.1)
                }
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11/scale, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 21/scale, height: 21/scale)
                    .background(.cyan, in: Circle())
                    .highPriorityGesture(transformGesture(item: item, handle: 8, scale: scale, origin: origin))
                    .position(x: item.width/2, y: -25/scale)
                Circle().strokeBorder(.yellow, lineWidth: 1.5/scale)
                    .frame(width: 10/scale, height: 10/scale)
                    .frame(width: 16/scale, height: 16/scale)
                    .contentShape(Rectangle())
                    .highPriorityGesture(transformGesture(item: item, handle: 9, scale: scale, origin: origin))
                    .position(x: item.width*item.anchorX, y: item.height*item.anchorY)
            }
        }
        .frame(width: item.width, height: item.height)
        .padding(32/scale)
        .rotationEffect(.degrees(item.rotation))
        .position(x: item.x, y: item.y)
    }

    private func transformGesture(item: StudioItem, handle: Int, scale: Double, origin: CGPoint) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("studioViewport"))
            .onChanged { value in
                guard !model.clean, !item.locked else { return }
                if originals.isEmpty { originals = model.items; model.beginGesture() }
                guard let old = originals.first(where: { $0.id == item.id }),
                      let idx = model.items.firstIndex(where: { $0.id == item.id }) else { return }
                let delta = CGPoint(x: value.translation.width/scale, y: value.translation.height/scale)
                if handle < 8 {
                    let flags = NSEvent.modifierFlags
                    model.items[idx] = StudioGeometry.resize(old, handle: handle, delta: delta, proportional: flags.contains(.shift) || model.aspectLocked, centered: flags.contains(.option))
                } else if handle == 8 {
                    let a = canvasPoint(value.startLocation, scale: scale, origin: origin)
                    let b = canvasPoint(value.location, scale: scale, origin: origin)
                    let localPivot = CGPoint(x: (old.anchorX-0.5)*old.width, y: (old.anchorY-0.5)*old.height)
                    let oldPivot = StudioGeometry.rotated(localPivot, degrees: old.rotation)
                    let pivot = CGPoint(x: old.x+oldPivot.x, y: old.y+oldPivot.y)
                    let start = atan2(a.y-pivot.y, a.x-pivot.x)
                    let end = atan2(b.y-pivot.y, b.x-pivot.x)
                    var rotation = old.rotation + (end-start)*180 / .pi
                    if NSEvent.modifierFlags.contains(.shift) { rotation = (rotation/15).rounded()*15 }
                    let newPivot = StudioGeometry.rotated(localPivot, degrees: rotation)
                    model.items[idx].x = old.x + oldPivot.x - newPivot.x
                    model.items[idx].y = old.y + oldPivot.y - newPivot.y
                    model.items[idx].rotation = rotation
                } else {
                    let d = StudioGeometry.rotated(delta, degrees: -old.rotation)
                    model.items[idx].anchorX = min(1, max(0, old.anchorX + d.x / old.width))
                    model.items[idx].anchorY = min(1, max(0, old.anchorY + d.y / old.height))
                }
            }
            .onEnded { _ in
                if !originals.isEmpty { model.endGesture(); originals = [] }
            }
    }

    private func signalView(_ item: StudioItem) -> some View {
        let tint = studioTint(item.color)
        let value = sample(item.path, at: clock.time)
        let fraction = min(1, max(0, (value ?? 0) / signalMaximum(item.path)))
        return Group {
            if item.kind == "카메라" {
                GeometryReader { geo in
                    let w=geo.size.width/16, h=geo.size.height/9
                    let k=(item.fillCamera == true ? max(w,h) : min(w,h)) * (item.cropZoom ?? 1)
                    SyntheticCamera(clock:clock,source:item.path)
                        .frame(width:k*16,height:k*9)
                        .position(x:geo.size.width/2,y:geo.size.height/2)
                }.background(.black).clipped()
            } else if item.kind == "그래프" {
                traceLayer(item,tint:tint)
            } else if item.kind == "텍스트" {
                Text(item.name)
                    .font(.system(size: item.fontSize, weight: .semibold))
                    .foregroundStyle(tint)
                    .lineLimit(1).minimumScaleFactor(0.35)
                    .padding(.horizontal, 12)
            } else if item.kind == "도형" {
                RoundedRectangle(cornerRadius: 16).fill(tint)
            } else if item.kind == "원형" {
                ZStack {
                    Circle().stroke(tint.opacity(0.22), lineWidth: 8)
                    Circle().trim(from: 0, to: fraction).stroke(tint, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    VStack(spacing: 3) {
                        Text(item.name).font(.system(size: max(12, item.fontSize*0.42)))
                        Text(valueText(item)).font(.system(size: item.fontSize, weight: .semibold, design: .monospaced))
                            .lineLimit(1).minimumScaleFactor(0.35)
                    }.foregroundStyle(tint).padding(14)
                }.padding(8)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.name).font(.system(size: max(12, item.fontSize*0.42), weight: .medium))
                        .foregroundStyle(tint.opacity(0.8))
                    Text(valueText(item))
                        .font(.system(size: item.fontSize, weight: .semibold, design: .monospaced))
                        .foregroundStyle(tint)
                        .lineLimit(1).minimumScaleFactor(0.4)
                    if item.kind == "막대" {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(tint.opacity(0.2))
                                Capsule().fill(tint).frame(width: geo.size.width * fraction)
                            }
                        }.frame(height: 7)
                    }
                }.padding(.horizontal, 18)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(.black.opacity(item.backgroundAlpha ?? 0.62), in: RoundedRectangle(cornerRadius: 16))
        .overlay { if item.outline == true {Rectangle().strokeBorder(tint,lineWidth:3)} }
    }

    private func traceLayer(_ item:StudioItem,tint:Color)->some View {
        let now=clock.time
        let span:Double=item.traceSeconds ?? 30
        let label:String="\(item.path) · \(signalUnit(item.path)) · \(Int(span)) s"
        return Canvas { ctx,size in
            let axis=TimeAxis(range:(now-span)...now,width:size.width)
            var trace=Path(), connected=false
            for i in 0...400 {
                let x:Double=Double(size.width)*Double(i)/400.0
                guard let value=sample(item.path,at:axis.time(x)) else {connected=false;continue}
                let y:Double=Double(size.height)*(0.5-0.48*value/signalMaximum(item.path))
                let point=CGPoint(x:x,y:y)
                if connected {trace.addLine(to:point)} else {trace.move(to:point)}
                connected=true
            }
            ctx.stroke(trace,with:.color(tint),lineWidth:3)
        }.padding(12).clipped()
        .overlay(alignment:.bottomLeading){
            Text(verbatim:label)
                .font(.system(size:item.fontSize*0.55,design:.monospaced)).foregroundStyle(tint).padding(8)
        }
    }

    private func signalMaximum(_ path: String) -> Double {
        if path.contains("vEgo") || path.contains("targetSpeed") { return 120 }
        if path.contains("steeringAngle") { return 40 }
        if path.contains("aEgo") { return 2 }
        if path == "route.distance" { return 10 }
        return max(1, clock.duration)
    }

    private func valueText(_ item: StudioItem) -> String {
        let path=item.path
        guard let value = sample(path, at: clock.time) else { return "—" }
        if let digits=item.decimals {return String(format:"%.*f",min(4,max(0,digits)),value)+" "+signalUnit(path)}
        if path.contains("speed") || path.contains("vEgo") { return String(format: "%.0f km/h", value) }
        if path.contains("distance") { return String(format: "%.1f km", value) }
        if path.contains("aEgo") { return String(format: "%.2f m/s²", value) }
        if path.contains("steeringAngle") { return String(format: "%.1f°", value) }
        if path.contains("targetSpeed") { return String(format: "%.0f km/h", value) }
        if path == "route.time" { return String(format: "%.1f s", value) }
        return String(format: "%.0f", value)
    }

    @ViewBuilder private func canvasGuides(scale: Double) -> some View {
        Canvas { context, size in
            func line(_ a: CGPoint, _ b: CGPoint, color: Color, dash: [CGFloat] = []) {
                var path = Path(); path.move(to: a); path.addLine(to: b)
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1/scale, dash: dash))
            }
            if model.grid {
                for x in stride(from: 0.0, through: 1920, by: 40) { line(CGPoint(x: x,y: 0), CGPoint(x: x,y: 1080), color: .white.opacity(0.18)) }
                for y in stride(from: 0.0, through: 1080, by: 40) { line(CGPoint(x: 0,y: y), CGPoint(x: 1920,y: y), color: .white.opacity(0.18)) }
            }
            if model.safeArea {
                for inset in [54.0,108] {
                    let r = CGRect(x: inset*16/9, y: inset, width: size.width-2*inset*16/9, height: size.height-2*inset)
                    context.stroke(Path(r), with: .color(.white.opacity(0.6)), style: StrokeStyle(lineWidth: 1/scale, dash: [5/scale,4/scale]))
                }
            }
            if model.guides {
                for x in model.activeGuidesX { line(CGPoint(x: x,y: 0), CGPoint(x: x,y: 1080), color: .pink) }
                for y in model.activeGuidesY { line(CGPoint(x: 0,y: y), CGPoint(x: 1920,y: y), color: .pink) }
            }
        }
        .frame(width: 1920, height: 1080)
        .allowsHitTesting(false)
    }
}
