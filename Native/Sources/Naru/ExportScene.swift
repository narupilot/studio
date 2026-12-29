import Foundation
import CoreGraphics
import CoreText

/// A frozen composition and its source, shared by the editor and movie exporter.
struct StudioScene: Sendable, Equatable {
    let items: [StudioItem]
    let drive: DriveData?
    let duration: Double
    var mount: MountAdjustment = .zero
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.items == rhs.items && lhs.duration == rhs.duration && lhs.drive === rhs.drive && lhs.mount == rhs.mount
    }

    static func channels(_ items:[StudioItem]) -> Set<String> {
        Set(items.filter { $0.visible && !$0.path.isEmpty && !["카메라","텍스트","도형"].contains($0.kind) }.map(\.path))
    }
    static func needsModels(_ items:[StudioItem]) -> Bool {
        items.contains{$0.visible && ($0.projectsRoad || $0.activeOverlay != nil)}
    }
    static func traceLength(_ items:[StudioItem]) -> Double {
        items.lazy.filter { $0.visible && $0.kind == "그래프" }.map { min(120,max(1,$0.traceSeconds ?? 30)) }.max() ?? 0
    }
    func value(_ path: String, at time: Double) -> Double? {
        if let drive { return drive.value(path, at: time) }
        #if DEBUG
        return sample(path, at: time)
        #else
        return nil
        #endif
    }
    func unit(_ path: String) -> String {
        if let drive { return drive.unit(path) }
        #if DEBUG
        return signalUnit(path)
        #else
        return ""
        #endif
    }
    private func color(_ name: String) -> CGColor {
        switch name {
        case "흰색": return CGColor(gray: 1, alpha: 1)
        case "주황": return CGColor(red: 1, green: 0.55, blue: 0.12, alpha: 1)
        case "파랑": return CGColor(red: 0.18, green: 0.53, blue: 1, alpha: 1)
        case "분홍": return CGColor(red: 1, green: 0.3, blue: 0.62, alpha: 1)
        default: return CGColor(red: 0.25, green: 0.95, blue: 0.79, alpha: 1)
        }
    }
    private func maximum(_ path: String) -> Double {
        if path.contains("vEgo") || path.contains("targetSpeed") { return drive == nil ? 120 : 35 }
        if path.contains("steeringAngle") { return 40 }
        if path.contains("aEgo") { return 2 }
        if path == "route.distance" { return 10 }
        return max(1, duration)
    }
    private func text(_ string: String, at p: CGPoint, size: CGFloat, color: CGColor,
                      in ctx: CGContext, maxWidth: CGFloat = .greatestFiniteMagnitude, mono: Bool = false) {
        let font = CTFontCreateWithName((mono ? "Menlo-Bold" : "AppleSDGothicNeo-SemiBold") as CFString, max(1, size), nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attrs))
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let factor = width > maxWidth && width > 0 ? maxWidth / width : 1
        ctx.saveGState()
        ctx.translateBy(x: p.x, y: p.y)
        ctx.scaleBy(x: factor, y: -factor)
        ctx.textMatrix = .identity
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
    private func image(_ image: CGImage, in rect: CGRect, ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(origin: .zero, size: rect.size))
        ctx.restoreGState()
    }
    private func slate(_ rect: CGRect, ctx: CGContext) {
        ctx.setFillColor(CGColor(gray: 0.08, alpha: 1)); ctx.fill(rect)
        text("영상 없음", at: CGPoint(x: rect.minX + 24, y: rect.midY), size: 32,
             color: CGColor(gray: 0.75, alpha: 1), in: ctx, maxWidth: max(1, rect.width - 48))
    }
    #if DEBUG
    private func fixture(_ rect: CGRect, source: String, time: Double, ctx: CGContext) {
        ctx.saveGState()
        ctx.clip(to: rect)
        ctx.translateBy(x: rect.minX, y: rect.minY)
        ctx.scaleBy(x: rect.width / 960, y: rect.height / 540)
        ctx.setFillColor(CGColor(red: 0.4, green: 0.67, blue: 0.85, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 960, height: 540))
        for layer in 0..<4 {
            let k = Double(layer)
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 0, y: 540))
            for x in stride(from: 0.0, through: 960, by: 10) {
                let y = 165 + 31*k + sin(x/90 + k*8 + time/11)*30 + cos(x/41 + k)*14
                path.addLine(to: CGPoint(x: x, y: y))
            }
            path.addLine(to: CGPoint(x: 960, y: 540)); path.closeSubpath()
            ctx.setFillColor(CGColor(red: 0.37-k*0.082, green: 0.53-k*0.079, blue: 0.61-k*0.121, alpha: 1))
            ctx.addPath(path); ctx.fillPath()
        }
        let van = 480 + 70*sin(time/5) + (source == "Wide" ? 28 : 0)
        let road = CGMutablePath()
        road.move(to: CGPoint(x: van-8, y: 264))
        road.addLine(to: CGPoint(x: 950, y: 540)); road.addLine(to: CGPoint(x: 10, y: 540)); road.closeSubpath()
        ctx.setFillColor(CGColor(gray: 0.26, alpha: 1)); ctx.addPath(road); ctx.fillPath()
        ctx.setStrokeColor(CGColor(gray: 0.95, alpha: 1)); ctx.setLineWidth(3)
        for end in [10.0, 950.0] {
            ctx.move(to: CGPoint(x: van, y: 264)); ctx.addLine(to: CGPoint(x: end, y: 540)); ctx.strokePath()
        }
        for i in 0..<12 {
            let z = pow((Double(i)+time*1.6).truncatingRemainder(dividingBy: 12)/12, 3)
            ctx.fill(CGRect(x: van + (480-van)*z - 2, y: 264+276*z, width: 3+5*z, height: 2+13*z))
        }
        ctx.restoreGState()
    }
    #endif
    private func camera(_ source: String, at time: Double, rect: CGRect, fill: Bool, zoom: Double,
                        overlay: CameraOverlay?, ctx: CGContext) throws {
        ctx.saveGState(); defer { ctx.restoreGState() }
        ctx.clip(to: rect)
        ctx.beginTransparencyLayer(in:rect,auxiliaryInfo:nil)
        defer {ctx.endTransparencyLayer()}
        ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fill(rect)
        if let drive {
            guard let frame = try drive.media.imageForRendering(source, at: time) else { slate(rect, ctx: ctx); return }
            let sx = rect.width / CGFloat(frame.width), sy = rect.height / CGFloat(frame.height)
            let scale = (fill ? max(sx, sy) : min(sx, sy)) * max(1, CGFloat(zoom))
            let size = CGSize(width: CGFloat(frame.width)*scale, height: CGFloat(frame.height)*scale)
            let raster=CGRect(x:rect.midX-size.width/2,y:rect.midY-size.height/2,width:size.width,height:size.height)
            // Source and transparent ink share the exact same fit, user crop,
            // rotation, layer opacity and clip. Apply opacity only once.
            if let overlay,let stamp=drive.media.nearestStamp(source,at:time),
               let graphic=try CameraInk.render(overlay,drive:drive,stamp:stamp,width:frame.width,
                                                height:frame.height,mount:mount).image {
                image(frame,in:raster,ctx:ctx)
                image(graphic,in:raster,ctx:ctx)
            } else {
                image(frame,in:raster,ctx:ctx)
            }
        } else {
            #if DEBUG
            let scale = (fill ? max(rect.width/960, rect.height/540) : min(rect.width/960, rect.height/540)) * max(1, CGFloat(zoom))
            let size = CGSize(width: 960*scale, height: 540*scale)
            fixture(CGRect(x: rect.midX-size.width/2, y: rect.midY-size.height/2, width: size.width, height: size.height),
                    source: source, time: time, ctx: ctx)
            #else
            throw DriveFailure("열린 주행이 없습니다.")
            #endif
        }
    }
    static func formattedNumber(_ value: Double, digits: Int) -> String {
        let text = String(format: "%.*f", min(4, max(0, digits)), value)
        // Suppress only a sign on a rounded display zero. Analysis and
        // source values keep their full precision and direction.
        if text.first == "-", text.dropFirst().allSatisfy({ $0 == "0" || $0 == "." }) {
            return String(text.dropFirst())
        }
        return text
    }

    private func label(_ item: StudioItem, time: Double) -> String {
        guard let v = value(item.path, at: time), v.isFinite else { return "—" }
        let digits = item.decimals ?? (item.path == "route.distance" ? 1 : 0)
        let suffix = unit(item.path)
        return Self.formattedNumber(v, digits: digits) + (suffix.isEmpty ? "" : " " + suffix)
    }
    private func layer(_ item: StudioItem, at time: Double, ctx: CGContext) throws {
        guard item.width.isFinite, item.height.isFinite, item.width > 0, item.height > 0,
              item.x.isFinite, item.y.isFinite, item.rotation.isFinite else { return }
        ctx.saveGState(); defer { ctx.restoreGState() }
        ctx.setAlpha(min(1, max(0, item.opacity)))
        ctx.translateBy(x: item.x, y: item.y)
        ctx.rotate(by: item.rotation * .pi / 180)
        ctx.translateBy(x: -item.width/2, y: -item.height/2)
        let r = CGRect(x: 0, y: 0, width: item.width, height: item.height)
        let tint = color(item.color)
        let shape = CGPath(roundedRect: r, cornerWidth: 16, cornerHeight: 16, transform: nil)
        if item.projectsRoad {
            guard let drive else {slate(r,ctx:ctx);return}
            // Render in document units, independent of the editor zoom and
            // output size. No view capture, panel UI or inspector in the scene.
            let scale=max(1,r.height/540)
            let logical=CGSize(width:r.width/scale,height:r.height/scale)
            let request=RoadScene(drive:drive,time:time,settings:item.inference ?? .camera,
                                  size:logical,scale:scale,mount:mount)
            let picture=try request.draw()
            image(picture.image,in:r,ctx:ctx)
            if let note=picture.note {
                let height=min(r.height,22*scale)
                ctx.setFillColor(CGColor(gray:0,alpha:0.78))
                ctx.fill(CGRect(x:0,y:r.maxY-height,width:r.width,height:height))
                text(picture.source.title+" · "+note,at:CGPoint(x:6,y:r.maxY-height*0.3),
                     size:height*0.58,color:CGColor(gray:1,alpha:1),in:ctx,maxWidth:max(1,r.width-12))
            }
        } else if item.kind == "카메라" {
            try camera(item.path, at: time, rect: r, fill: item.fillCamera == true, zoom: item.cropZoom ?? 1, overlay:item.activeOverlay, ctx: ctx)
        } else if item.kind == "도형" {
            ctx.setFillColor(tint); ctx.addPath(shape); ctx.fillPath()
        } else {
            ctx.setFillColor(CGColor(gray: 0, alpha: min(1,max(0,item.backgroundAlpha ?? 0.62))))
            ctx.addPath(shape); ctx.fillPath()
            ctx.clip(to: r)
            if item.kind == "텍스트" {
                text(item.name, at: CGPoint(x: 12, y: r.midY + item.fontSize*0.34), size: item.fontSize,
                     color: tint, in: ctx, maxWidth: max(1, r.width-24))
            } else if item.kind == "그래프" {
                let span = min(120, max(1, item.traceSeconds ?? 30))
                let plot = r.insetBy(dx: 12, dy: 12)
                ctx.setStrokeColor(tint); ctx.setLineWidth(3)
                var connected = false
                for i in 0...240 {
                    let f = Double(i)/240
                    guard let v = value(item.path, at: time-span+span*f), v.isFinite else { connected = false; continue }
                    let p = CGPoint(x: plot.minX+plot.width*f, y: plot.midY-plot.height*0.48*v/maximum(item.path))
                    if connected { ctx.addLine(to: p) } else { ctx.move(to: p) }
                    connected = true
                }
                ctx.strokePath()
                text(item.path + " · " + unit(item.path), at: CGPoint(x: 12, y: r.height-8),
                     size: max(10, item.fontSize*0.55), color: tint, in: ctx, maxWidth: max(1,r.width-24), mono: true)
            } else {
                let size = max(10, min(300, item.fontSize))
                if item.kind == "원형" {
                    let radius = max(1, min(r.width,r.height)/2-8)
                    ctx.setStrokeColor(tint.copy(alpha: 0.22) ?? tint); ctx.setLineWidth(8)
                    ctx.strokeEllipse(in: CGRect(x: r.midX-radius,y: r.midY-radius,width: radius*2,height: radius*2))
                    let fraction = min(1,max(0,(value(item.path, at: time) ?? 0)/maximum(item.path)))
                    ctx.setStrokeColor(tint)
                    ctx.addArc(center: CGPoint(x: r.midX,y: r.midY), radius: radius, startAngle: -.pi/2,
                               endAngle: -.pi/2 + CGFloat(fraction)*2*CGFloat.pi, clockwise: false)
                    ctx.strokePath()
                }
                text(item.name, at: CGPoint(x: 18, y: r.midY-size*0.25), size: max(12,size*0.42),
                     color: tint, in: ctx, maxWidth: max(1,r.width-36))
                text(label(item, time: time), at: CGPoint(x: 18, y: r.midY+size*0.8), size: size,
                     color: tint, in: ctx, maxWidth: max(1,r.width-36), mono: true)
                if item.kind == "막대" {
                    let fraction = min(1,max(0,(value(item.path, at: time) ?? 0)/maximum(item.path)))
                    ctx.setFillColor(tint.copy(alpha: 0.22) ?? tint); ctx.fill(CGRect(x: 18,y: r.height-15,width: max(1,r.width-36),height: 7))
                    ctx.setFillColor(tint); ctx.fill(CGRect(x: 18,y: r.height-15,width: max(1,r.width-36)*fraction,height: 7))
                }
            }
        }
        if item.outline == true {
            ctx.setStrokeColor(tint); ctx.setLineWidth(3); ctx.addPath(shape); ctx.strokePath()
        }
    }
    /// Context uses a bottom-left origin. The scene is always authored in 1920 × 1080 top-left coordinates.
    func draw(in ctx: CGContext, size: CGSize, time: Double) throws {
        ctx.saveGState(); defer { ctx.restoreGState() }
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: size.width/1920, y: -size.height/1080)
        let canvas = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        ctx.clip(to: canvas)
        // Keep the legacy background for documents without a full-frame
        // camera. An explicit camera already owns its letterbox and backdrop.
        let bottom=items.first(where:\.visible)
        if bottom?.kind != "카메라" || bottom?.bounds != canvas || bottom?.opacity != 1 || bottom?.rotation != 0 {
            try camera("Road", at:time,rect:canvas,fill:true,zoom:1,overlay:nil,ctx:ctx)
        }
        for item in items where item.visible { try layer(item, at: time, ctx: ctx) }
    }
    func image(at time: Double, size: CGSize = CGSize(width: 1920, height: 1080)) async throws -> CGImage {
        try await MediaWorkers.playback.run { try render(at: time, size: size) }
    }

    private func render(at time: Double, size: CGSize) throws -> CGImage {
        let width = Int(size.width), height = Int(size.height)
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width*4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try draw(in: ctx, size: size, time: time)
        guard let image = ctx.makeImage() else { throw CocoaError(.fileReadUnknown) }
        return image
    }
}
