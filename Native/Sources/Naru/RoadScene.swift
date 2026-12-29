import Foundation
import CoreGraphics
import CoreText

/// A decoded exposure, its model and its overlays are committed together.
/// This value contains no leases on the decoders or the complete log window.
struct RoadPicture: Sendable {
    let image: CGImage
    let source: RoadSource
    let note: String?
    let detail: String
    let frameID: Int?
    let modelNS: Int64?
}

struct RoadScene: Sendable {
    let drive: DriveData
    let time: Double
    let settings: InferenceSettings
    let size: CGSize
    let scale: Double
    var mount: MountAdjustment = .zero

    // Synchronous on a media worker only. Keep the transform in points, and
    // adjust backing resolution, never the relative ground scale, on Retina.
    func draw() throws -> RoadPicture {
        try Task.checkCancellation()
        guard size.width.isFinite, size.height.isFinite, size.width >= 1, size.height >= 1,
              scale.isFinite, scale > 0 else { throw DriveFailure("표시할 공간이 없습니다.") }
        let ratio=min(scale,2048/max(size.width,size.height))
        let width=max(1,Int((size.width*ratio).rounded())), height=max(1,Int((size.height*ratio).rounded()))
        let area=CGRect(origin:.zero,size:size)
        let plane=RoadPlane(size:size,distance:settings.metres)
        let pixels=RoadPlane(size:CGSize(width:width,height:height),distance:settings.metres)
        let frames=RoadFrames.resolve(drive.media,at:time,source:settings.source)
        var frame=drive.inference(at:time,camera:frames.reference,adjustment:mount)
        var background: GroundRenderer.Output?
        var note: String?
        let inputs=settings.source
        if inputs != .diagram {
            do {
                guard frames.reference != nil else { throw DriveFailure("촬영 시각이 확인된 영상 없음") }
                var problem: String?
                func input(_ stamp:FrameStamp?, sensor:Int?, wide:Bool) throws -> GroundRenderer.Input? {
                    guard let stamp else { return nil }
                    try Task.checkCancellation()
                    guard let ns=stamp.captureNS,let calib=drive.calibration(at:ns) else {
                        problem="유효한 카메라 보정값 없음";return nil
                    }
                    guard let lens=RoadLens(sensor:sensor,wide:wide,calibration:calib,adjustment:mount) else {
                        problem="렌즈 또는 보정값 미확인"; return nil
                    }
                    do {
                        guard let buffer=try drive.media.sensorBuffer(stamp) else {
                            problem="원본 프레임 없음"; return nil
                        }
                        return GroundRenderer.Input(buffer:buffer,lens:lens)
                    } catch {
                        try Task.checkCancellation()
                        problem=error.localizedDescription; return nil
                    }
                }
                let road=try input(frames.road,sensor:frame.roadSensor,wide:false)
                let wide=try input(frames.wide,sensor:frame.wideSensor,wide:true)
                guard road != nil || wide != nil else { throw DriveFailure(problem ?? "전방 영상 없음") }
                let result=try GroundRenderer.shared.get().draw(road:road,wide:wide,plane:pixels,roadStart:mount.roadStart)
                background=result
                if result.source == .wide, frames.road != nil {
                    frame=drive.inference(at:time,camera:frames.wide,adjustment:mount)
                }
                if result.source != inputs {
                    note=problem ?? "동기화된 두 영상 없음"
                } else if !frame.matchedFrame && !settings.layers.isDisjoint(with:[.lanes,.path,.edges,.predictions]) {
                    note="일치하는 모델 프레임 없음"
                }
            } catch {
                try Task.checkCancellation()
                note=error.localizedDescription
            }
        }
        if background == nil, !frame.matchedFrame {
            // A log-only panel can use publication time, never substitute a
            // time-neighboring model for an image with a missing frame ID.
            frame=drive.inference(at:time,adjustment:mount)
            if frame.model?.lines.isEmpty != false && frame.selected.isEmpty && frame.otherTracks.isEmpty {
                note=note ?? "현재 시각의 추론 데이터 없음"
            } else if frames.reference != nil {
                note=note ?? "프레임 미확인 · 메시지 시각 기준"
            }
        }
        try Task.checkCancellation()
        guard let ctx=CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:0,
                  space:CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
        else {throw DriveFailure("전방 장면을 그릴 수 없습니다.")}
        ctx.translateBy(x:0,y:Double(height))
        ctx.scaleBy(x:Double(width)/size.width,y:-Double(height)/size.height)
        ctx.setFillColor(CGColor(red:0.057,green:0.081,blue:0.103,alpha:1)); ctx.fill(area)
        if let background {
            ctx.saveGState()
            ctx.translateBy(x:0,y:size.height); ctx.scaleBy(x:1,y:-1)
            ctx.draw(background.image,in:area); ctx.restoreGState()
        }
        var ink=RoadOverlay(ctx:ctx,plane:plane,layers:settings.layers)
        ink.draw(frame,retain:settings.showWhileInactive)
        try Task.checkCancellation()
        guard let image=ctx.makeImage() else {throw DriveFailure("전방 장면 생성 실패")}
        let actual=background?.source ?? .diagram
        let stamp=actual == .diagram ? (frame.matchedFrame ? frames.reference:nil) : (actual == .wide ? frames.wide : frames.road)
        var details=[actual.title]
        if actual == .blend, let dt=frames.offsetNS {details.append(String(format:"Δ %.3f ms",Double(dt)*1e-6))}
        if let note {details.append(note)}
        for lead in frame.selected where settings.layers.contains(lead.primary ? .primary:.secondary) {
            details.append((lead.primary ? "주 선행차 ":"다른 선행차 ")+String(format:"%.1f m",lead.distance))
            if settings.layers.contains(.relativeAcceleration),let a=lead.acceleration,let ego=frame.ego {
                details.append(String(format:"상대가속도 %+.1f m/s²",a-ego.acceleration))
            }
        }
        if settings.layers.contains(.traffic) && !frame.traffic.isEmpty {details.append("추정 이동체 \(frame.traffic.count)개")}
        if settings.layers.contains(.tracks) {details.append("반사점 \(frame.otherTracks.count)개")}
        return RoadPicture(image:image,source:actual,note:note,detail:details.joined(separator:" · "),
                           frameID:stamp?.frameID,modelNS:frame.model?.ns)
    }
}

private struct RoadOverlay {
    let ctx: CGContext
    let plane: RoadPlane
    let layers: Set<InferenceLayer>
    private static let shadow=CGColor(gray:0,alpha:0.77)
    private static let white=CGColor(gray:1,alpha:0.94)
    private static let lilac=CGColor(red:0.84,green:0.73,blue:1,alpha:1)
    private var area: CGRect { CGRect(origin:.zero,size:plane.size) }
    private var labels: RoadLabels

    init(ctx:CGContext,plane:RoadPlane,layers:Set<InferenceLayer>) {
        self.ctx=ctx; self.plane=plane; self.layers=layers
        labels=RoadLabels(ctx:ctx,area:CGRect(origin:.zero,size:plane.size))
    }

    private func stroke(_ path: CGPath, color: CGColor, width: Double) {
        ctx.addPath(path); ctx.setLineWidth(width+2); ctx.setStrokeColor(Self.shadow); ctx.strokePath()
        ctx.addPath(path); ctx.setLineWidth(width); ctx.setStrokeColor(color); ctx.strokePath()
    }

    private mutating func grid() {
        let step=[1,2,5,10,20,25,50,100].first {Double($0)*plane.scale>=40} ?? 100
        ctx.saveGState()
        ctx.setLineWidth(0.8)
        ctx.setLineDash(phase:0,lengths:[4,5])
        ctx.setStrokeColor(CGColor(gray:1,alpha:0.36))
        for m in stride(from:step,through:Int(plane.distance),by:step) {
            let p=plane.point(forward:Double(m),right:0)
            ctx.move(to:CGPoint(x:0,y:p.y));ctx.addLine(to:CGPoint(x:plane.size.width,y:p.y));ctx.strokePath()
            labels.draw("\(m) m",point:p,color:Self.white,small:true,grid:true)
        }
        ctx.restoreGState()
    }


    private func markings(_ frame:InferenceFrame,brush:RoadBrush,retain:Bool) {
        guard let model=frame.model else {return}
        let light=frame.lighting
        if layers.contains(.lanes) {brush.markings(model,lighting:light,edges:false,retain:retain)}
        if layers.contains(.edges) {brush.markings(model,lighting:light,edges:true,retain:retain)}
        let path=RoadVertex.ordered(model.lines["position0"] ?? [],acceleration:model.accelerations)
        if layers.contains(.path) {
            let limit=model.pathLimit(lead:frame.selected.first(where:\.primary))
            brush.ribbon(path,limit:limit,longitudinal:frame.longitudinal,visibility:retain ? 1:light.visibility)
        }
        guard frame.longitudinal==true,frame.radar != nil,light.available || frame.ego?.braking==true else {return}
        if layers.contains(.stop),let d=frame.plannedStop {
            brush.stop(at:d,model:model,path:path,visibility:light.visibility)
        }
        // Mici draws a white bar for the two planned leads. An e2e plan
        // may choose a different position than the fused radar selection.
        guard layers.contains(.leadBars),!path.isEmpty else {return}
        for (i,bar) in frame.leadBars.enumerated() {
            guard let p=bar.position,layers.contains(i==0 ? .primary:.secondary) else {continue}
            brush.bar(at:p,left:-0.9,right:0.9,route:path,alpha:bar.strength*(0.4+0.4*light.visibility))
        }
    }

    private mutating func predictions(_ leads:[LeadPrediction],brush:RoadBrush,displayed:Set<Int>) {
        for lead in leads where !displayed.contains(lead.slot) {
            let points=lead.vertices
            guard let v=points.first else {continue}
            let p=plane.point(forward:v.x,right:v.y)
            brush.ribbon(points,limit:100,longitudinal:true,visibility:Double(lead.probability),vehicle:true)
            if area.contains(p) && layers.contains(.labels) {
                let offset=String(format:"%g",lead.offset)
                labels.draw("M\(lead.slot+1) +\(offset)s "+String(format:"%.0f%%",lead.probability*100),
                      point:p,color:Self.lilac,small:true,left:lead.slot%2==1)
            }
        }
    }

    mutating func draw(_ frame:InferenceFrame,retain:Bool) {
        ctx.setLineCap(.round);ctx.setLineJoin(.round)
        let brush=RoadBrush(ctx:ctx,plane:plane)
        if layers.contains(.grid) {grid()}
        markings(frame,brush:brush,retain:retain)
        let vehicles=frame.vehicles(layers)
        var displayed=Set<Int>()
        for vehicle in vehicles.reversed() {
            guard vehicle.estimated ? layers.contains(.projections) : layers.contains(.forecasts) else {continue}
            if let slot=vehicle.modelSlot {displayed.insert(slot)}
            brush.ribbon(vehicle.path,limit:plane.distance,longitudinal:true,visibility:vehicle.candidate ? 0.8:1,
                         vehicle:true,estimated:vehicle.estimated)
        }
        if layers.contains(.tracks) {
            let points=CGMutablePath()
            for target in frame.otherTracks where !vehicles.contains(where:{$0.target.duplicates(target)}) {
                let p=plane.point(forward:target.forward,right:target.right)
                if area.contains(p) {points.addEllipse(in:CGRect(x:p.x-2,y:p.y-2,width:4,height:4))}
            }
            stroke(points,color:CGColor(gray:0.95,alpha:0.86),width:1.1)
        }
        let visible=vehicles.map{($0,VehicleGlyph($0.target,plane:plane,
            course:layers.contains(.movement) ? $0.course:nil,acceleration:$0.acceleration))}
            .filter{area.contains($0.1.point)}
        for (_,glyph) in visible {labels.occupied.append(glyph.footprint)}
        for (vehicle,glyph) in visible {
            let rows=vehicle.caption(layers)
            if !rows.isEmpty {
                labels.draw(glyph.badge+" "+rows.joined(separator:"\n"),point:glyph.point,color:glyph.color,
                      small:vehicle.candidate,left:glyph.point.x<area.midX,inset:max(glyph.point.x-glyph.footprint.minX,glyph.footprint.maxX-glyph.point.x)+4)
            }
        }
        if layers.contains(.predictions) {predictions(frame.model?.leads ?? [],brush:brush,displayed:displayed)}
        for (_,glyph) in visible.reversed() {glyph.draw(ctx)}
    }
}

/// Collision-aware text used in both the bird's-eye plane and the sensor view.
struct RoadLabels {
    let ctx: CGContext
    let area: CGRect
    private static let shadow=CGColor(gray:0,alpha:0.77)
    private static let font=CTFontCreateWithName("Menlo-Bold" as CFString,11,nil)
    private static let small=CTFontCreateWithName("Menlo" as CFString,9.5,nil)
    var occupied=[CGRect]()
    mutating func draw(_ text:String, point:CGPoint, color:CGColor, small:Bool=false,
                                grid:Bool=false, left:Bool=false, inset:Double=12, below:Bool=false) {
        let attrs:[NSAttributedString.Key:Any]=[
            .init(kCTFontAttributeName as String):small ? Self.small : Self.font,
            .init(kCTForegroundColorAttributeName as String):color]
        let lines=text.split(separator:"\n").map {
            CTLineCreateWithAttributedString(NSAttributedString(string:String($0),attributes:attrs))
        }
        guard let widest=lines.map({CTLineGetTypographicBounds($0,nil,nil,nil)}).max() else {return}
        let pitch=small ? 12.0:14.0
        let w=ceil(widest)+9, h=(small ? 15.0:18.0)+Double(lines.count-1)*pitch
        let room=area.insetBy(dx:2,dy:2)
        guard room.width>=w,room.height>=h else {return}
        let lhs=point.x-w-inset, rhs=point.x+inset
        var options=grid ? [4.0] : left ? [lhs,rhs] : [rhs,lhs]
        if below {options.insert(point.x-w/2,at:0)}
        let offsets=below ? [h/2+7,1.5*h+10,2.5*h+13,3.5*h+16,-h-2] : [0.0,-h-2,h+2,-2*h-4,2*h+4]
        for offset in offsets {
            if grid && offset != 0 {break}
            for x in options {
                let y=max(room.minY,min(room.maxY-h,point.y-h/2+offset))
                let r=CGRect(x:x,y:y,width:w,height:h)
                guard room.contains(r),!occupied.contains(where:{$0.intersects(r)}) else {continue}
                if abs(offset)>0 {
                    let end=below ? CGPoint(x:min(r.maxX-4,max(r.minX+4,point.x)),y:offset>0 ? r.minY:r.maxY)
                        : CGPoint(x:x<point.x ? r.maxX:r.minX,y:r.midY)
                    ctx.saveGState()
                    if below {
                        // Do not strike through an earlier vehicle's numbers.
                        for box in occupied where !box.contains(point) {
                            ctx.addRect(area);ctx.addRect(box);ctx.clip(using:.evenOdd)
                        }
                        ctx.move(to:point);ctx.addLine(to:end)
                        ctx.setLineWidth(2);ctx.setStrokeColor(CGColor(gray:0,alpha:0.5));ctx.strokePath()
                    }
                    ctx.move(to:point);ctx.addLine(to:end)
                    ctx.setLineWidth(1);ctx.setStrokeColor(color);ctx.strokePath()
                    ctx.restoreGState()
                }
                ctx.setFillColor(Self.shadow)
                ctx.addPath(CGPath(roundedRect:r,cornerWidth:3,cornerHeight:3,transform:nil)); ctx.fillPath()
                ctx.saveGState()
                ctx.translateBy(x:r.minX+4.5,y:r.minY+(small ? 10.5:13))
                ctx.scaleBy(x:1,y:-1);ctx.textMatrix = .identity
                for (index,line) in lines.enumerated() {
                    ctx.textPosition=CGPoint(x:0,y:-Double(index)*pitch)
                    CTLineDraw(line,ctx)
                }
                ctx.restoreGState()
                occupied.append(r.insetBy(dx:-1,dy:-1)); return
            }
        }
    }
}
