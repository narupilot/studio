import Foundation
import CoreGraphics

/// A decoded exposure, its model and its overlays are committed together.
/// This value contains no leases on the decoders or the complete log window.
struct RoadPicture: Sendable {
    let image: CGImage
    let source: RoadSource
    let note: String?
    let detail: String
    let frameID: Int?
    let modelNS: Int64?
    var observation:String? = nil
    var observations:[LeadPrediction]?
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
        let hasFusedLead = !settings.layers.isDisjoint(with:[.primary,.secondary])
        let movingReturns = settings.layers.contains(.traffic) ||
            (hasFusedLead && !settings.layers.isDisjoint(with:[.movement,.projections]))
        var frame=drive.inference(at:time,camera:frames.reference,adjustment:mount,movingReturns:movingReturns)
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
                    frame=drive.inference(at:time,camera:frames.wide,adjustment:mount,movingReturns:movingReturns)
                }
                if result.source != inputs {
                    note=problem ?? "동기화된 두 영상 없음"
                } else if !frame.matchedFrame && !settings.layers.isDisjoint(with:[.lanes,.path,.edges,.predictions,.modelLeads]) {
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
            frame=drive.inference(at:time,adjustment:mount,movingReturns:movingReturns)
            if frame.model?.lines.isEmpty != false && frame.recordedLeads.isEmpty &&
               frame.selected.isEmpty && frame.otherTracks.isEmpty {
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
        let observation=frame.observationSummary(settings.layers)
        if let observation {details.append(observation)}
        return RoadPicture(image:image,source:actual,note:note,detail:details.joined(separator:" · "),
                           frameID:stamp?.frameID,modelNS:frame.model?.ns,observation:observation,observations:frame.model?.leads)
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
            labels.grid("\(m) m",at:p.y,color:Self.white)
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

    private func predictions(_ leads:[LeadPrediction],brush:RoadBrush,displayed:Set<Int>) -> [(String,CGRect)] {
        var captions=[(String,CGRect)]()
        for lead in leads where !displayed.contains(lead.slot) {
            let points=lead.vertices
            guard let v=points.first else {continue}
            let p=plane.point(forward:v.x,right:v.y)
            brush.ribbon(points,limit:100,longitudinal:true,visibility:Double(lead.probability),vehicle:true)
            if area.contains(p) && layers.contains(.labels) {
                let offset=String(format:"%g",lead.offset)
                let label="M\(lead.slot+1) +\(offset)s "+String(format:"%.0f%%",lead.probability*100)
                captions.append((label,CGRect(x:p.x-3,y:p.y-3,width:6,height:6)))
            }
        }
        return captions
    }

    mutating func draw(_ frame:InferenceFrame,retain:Bool) {
        ctx.setLineCap(.round);ctx.setLineJoin(.round)
        let brush=RoadBrush(ctx:ctx,plane:plane)
        if layers.contains(.grid) {grid()}
        markings(frame,brush:brush,retain:retain)
        let vehicles=frame.vehicles(layers)
        let readouts=frame.readouts(layers,vehicles:vehicles)
        var displayed=Set<Int>()
        if layers.contains(.forecasts) {
            for value in readouts {
                guard let prediction=value.model else {continue}
                displayed.insert(prediction.slot)
                brush.ribbon(prediction.vertices,limit:plane.distance,longitudinal:true,
                             visibility:Double(prediction.probability),vehicle:true)
            }
        }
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
        // Ribbons belong behind all readouts. Keep optional model
        // hypotheses from displacing the measured vehicles' captions.
        let forecasts=layers.contains(.predictions)
            ? predictions(frame.model?.leads ?? [],brush:brush,displayed:displayed) : []
        let visible=readouts.map{($0,VehicleGlyph(forward:$0.forward,right:$0.right,role:$0.role,plane:plane,
            course:layers.contains(.movement) ? $0.course:nil,acceleration:$0.acceleration))}
            .filter{area.contains($0.1.point)}
        for (_,glyph) in visible {labels.occupied.append(glyph.footprint)}
        for (vehicle,glyph) in visible {
            if vehicle.hasTelemetry {
                labels.add(vehicle.label,above:glyph.footprint,
                            color:glyph.color,small:vehicle.candidate)
            }
        }
        labels.paint()
        for (text,mark) in forecasts {labels.add(text,above:mark,color:Self.lilac,small:true)}
        labels.paint()
        for (_,glyph) in visible.reversed() {glyph.draw(ctx)}
    }
}
