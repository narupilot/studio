import Foundation
import CoreGraphics
import CoreText
import simd

/// Only graphics are projected. This configuration carries no camera crop,
/// panel dimensions or copy of the route's installation.
struct CameraOverlay: Codable, Equatable, Sendable {
    var enabled = false
    var layers: Set<InferenceLayer> = [.lanes,.edges,.path,.stop,.leadBars]
    var showWhileInactive = false
    static let choices: [InferenceLayer] = [.path,.lanes,.edges,.leadBars,.stop,.primary,.secondary,.traffic,.labels,.relativeAcceleration]
    static func supports(_ source:String) -> Bool {source=="Road" || source=="Wide"}
}

extension DriveData {
    /// An idle prefetch or a graph subscription can publish another immutable
    /// window over exactly the same camera/model records. Keep the renderer's
    /// queued samples only if every relevant model slice is still present.
    func preservesProjection(of old:DriveData, at time:Double, source:String) -> Bool {
        guard plan === old.plan, !partial, !old.partial, !pendingSignals, !old.pendingSignals,
              let stamp=media.nearestStamp(source,at:time),old.media.nearestStamp(source,at:time)==stamp else {return false}
        let start=stamp.t-RoutePlan.modelHistory
        // Successors handed to AVFoundation extend at most half a second.
        let end=stamp.t+0.5+RoutePlan.modelTail
        func relevant(_ slice:SegmentSlice) -> Bool {
            slice.end>=start && slice.start<=end && slice.demand.model && slice.complete
        }
        let before=old.slices.filter(relevant)
        let after=slices.filter(relevant)
        return !before.isEmpty && before.count==after.count && zip(before,after).allSatisfy {
            $0.id==$1.id && $0.origin==$1.origin && $0.startNS==$1.startNS && $0.endNS==$1.endNS
        }
    }
}

/// Shared by the render worker and the inspector. A correction is applied
/// only after, and in addition to, a valid log calibration and sensor ID.
struct CameraRegistration: Sendable {
    let lens: RoadLens
    let calibration: RoadCalibration
    let model: ModelSample

    init(_ drive:DriveData,stamp:FrameStamp,mount:MountAdjustment) throws {
        guard CameraOverlay.supports(stamp.source),let ns=stamp.captureNS,ns>0,
              drive.media.isSensorFrame(stamp) else {
            throw DriveFailure("원본 전방 카메라와 촬영 시각 필요")
        }
        guard !drive.pendingSignals,let slice=drive.slices.first(where:{$0.id==stamp.segment}),
              slice.demand.model else {throw DriveFailure("주행 추론 준비 중")}
        guard let value=drive.calibration(at:ns) else {throw DriveFailure("이 시점의 장착 보정값 없음")}
        guard let pass=drive.modelForExposure(stamp) else {throw DriveFailure("촬영 프레임과 일치하는 모델 없음")}
        let wide=stamp.source=="Wide"
        guard !wide || value.wideRotation != nil else {throw DriveFailure("광각 렌즈 보정값 없음")}
        let sensor=slice.info[wide ? "wideSensor":"roadSensor"].flatMap(Int.init)
        guard let lens=RoadLens(sensor:sensor,wide:wide,calibration:value,adjustment:mount) else {
            throw DriveFailure("렌즈 또는 장착 보정값 미확인")
        }
        self.lens=lens
        calibration=value
        model=pass
    }
}

struct CameraInk: Sendable {
    var image: CGImage?
    var note: String?
    var modelNS: Int64?
    var calibrationNS: Int64?

    /// The graphics, calibration and frame are resolved together. A log-only
    /// time lookup is never allowed to annotate an unrelated exposure.
    static func render(_ settings: CameraOverlay, drive: DriveData, stamp: FrameStamp,
                       width: Int, height: Int, mount: MountAdjustment) throws -> Self {
        try Task.checkCancellation()
        guard settings.enabled, !settings.layers.isEmpty else {return Self()}
        let registration:CameraRegistration
        do {registration=try CameraRegistration(drive,stamp:stamp,mount:mount)}
        catch let issue as DriveFailure {return Self(note:issue.message)}
        let lens=registration.lens,model=registration.model,calibration=registration.calibration
        guard lens.accepts(width:width,height:height) else {return Self(note:"센서와 원본 영상 크기 불일치")}
        let frame=drive.inference(at:stamp.t,camera:stamp,adjustment:mount,
                                  movingReturns:settings.layers.contains(.traffic))
        let painter=CameraPainter(lens:lens,settings:settings,roadStart:mount.roadStart)
        let image=try painter.draw(frame:frame,model:model)
        return Self(image:image,modelNS:model.ns,calibrationNS:calibration.ns)
    }
}

/// Clip before the perspective divide. A strip close to or behind the lens
/// must never wrap around the horizon or stretch the raster to fit a panel.
struct SensorProjection {
    let lens: RoadLens

    func polygon(_ vertices: [SIMD3<Double>]) -> [CGPoint] {
        var points=vertices.map(lens.ray)
        guard points.allSatisfy({$0.x.isFinite && $0.y.isFinite && $0.z.isFinite}) else {return []}
        let limits: [(SIMD3<Double>) -> Double] = [
            {$0.z-0.01}, {$0.x}, {$0.z-$0.x}, {$0.y}, {$0.z-$0.y}
        ]
        for signed in limits {
            guard var last=points.last,points.count>=3 else {return []}
            var before=signed(last)
            var next=[SIMD3<Double>]()
            next.reserveCapacity(points.count+2)
            for point in points {
                let d=signed(point)
                if (d>=0) != (before>=0) {
                    next.append(last+(point-last)*(before/(before-d)))
                }
                if d>=0 {next.append(point)}
                last=point
                before=d
            }
            points=next
        }
        return points.map {CGPoint(x:$0.x/$0.z*lens.sensorSize.width,y:$0.y/$0.z*lens.sensorSize.height)}
    }

    func strip(_ vertices: [RoadVertex], halfWidth: Double, lane: Bool) -> [CGPoint] {
        guard vertices.count>=2,halfWidth>0 else {return []}
        func edge(_ vertex: RoadVertex, _ width:Double) -> SIMD3<Double> {
            // modelV2.position.z is relative to the trajectory. laneLines.z
            // and roadEdges.z are already referenced to camera height.
            SIMD3(vertex.x,vertex.y+width,vertex.z-(lane ? lens.recordedHeight : 0))
        }
        return polygon(vertices.map{edge($0,-halfWidth)} + vertices.reversed().map{edge($0,halfWidth)})
    }

    struct VehicleMark {
        let center:CGPoint
        let half:CGFloat
        let clearance:CGRect
    }

    /// A radar contact is at road level. Reserve visual space above it
    /// using the same calibrated ray as the road, including slope and roll.
    /// 1.9 m is a typography margin only. It is never drawn as a box,
    /// stored as a measurement or used in the tracking/forecast model.
    func vehicleMark(at ground:SIMD3<Double>, scale:Double) -> VehicleMark? {
        guard scale.isFinite,scale>0,ground.x>0,let p=lens.pixel(ground),
              CGRect(origin:.zero,size:lens.sensorSize).contains(p) else {return nil}
        let center=CGPoint(x:p.x/scale,y:p.y/scale+5)
        let half=max(6,min(40,0.76*lens.focal/ground.x/scale))
        let top=lens.pixel(ground-SIMD3(0,0,1.9))
        let y=max(0,min(center.y-16,(top?.y ?? 0)/scale))
        let radius=half+max(2,half/4)
        let space=CGRect(x:center.x-radius,y:y,width:2*radius,height:center.y+5-y)
        return VehicleMark(center:center,half:half,clearance:space)
    }

    /// A lead bar follows the road's slope and curvature, not the image rows.
    /// Start/end distances are converted to pixels before limiting bar depth.
    func bar(at vertex: RoadVertex, edges: (Double,Double), path: [RoadVertex]) -> [CGPoint] {
        let far=vertex.x, near=far-min(6,0.25*far)
        guard far>0,far<100,edges.0<edges.1,
              let p=RoadVertex.interpolate(path,at:far),let q=RoadVertex.interpolate(path,at:near) else {return []}
        func corner(_ sample: RoadVertex,_ side: Double) -> CGPoint? {
            lens.pixel(SIMD3(sample.x,vertex.y+sample.y-p.y+side,sample.z))
        }
        guard let a=corner(p,edges.0),let b=corner(p,edges.1),
              let c=corner(q,edges.0),let d=corner(q,edges.1) else {return []}
        let length=hypot(c.x+d.x-a.x-b.x,c.y+d.y-a.y-b.y)/2
        guard length.isFinite,length>1e-3 else {return []}
        let fraction=min(10,max(3,length))/length
        return [a, CGPoint(x:a.x+(c.x-a.x)*fraction,y:a.y+(c.y-a.y)*fraction),
                CGPoint(x:b.x+(d.x-b.x)*fraction,y:b.y+(d.y-b.y)*fraction), b]
    }
}

/// Pure sensor-space drawing, shared by AVFoundation playback and Studio.
/// The transparent bitmap has the same origin, dimensions and aspect as the
/// decoded image. No horizon centring, device display zoom or UI margins.
private struct CameraPainter {
    let lens: RoadLens
    let settings: CameraOverlay
    let roadStart:Double
    private var projection: SensorProjection {SensorProjection(lens:lens)}

    func draw(frame: InferenceFrame, model: ModelSample) throws -> CGImage? {
        let width=Int(lens.sensorSize.width),height=Int(lens.sensorSize.height)
        let info=CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let space=CGColorSpace(name:CGColorSpace.sRGB),
              let ctx=CGContext(data:nil,width:width,height:height,bitsPerComponent:8,
                                bytesPerRow:width*4,space:space,bitmapInfo:info)
        else {throw DriveFailure("카메라 그래픽 버퍼를 만들 수 없습니다.")}
        ctx.translateBy(x:0,y:CGFloat(height))
        ctx.scaleBy(x:1,y:-1)
        let bounds=CGRect(origin:.zero,size:lens.sensorSize)
        ctx.clear(bounds)
        var painted=false
        func shape(_ points:[CGPoint]) -> Bool {
            guard points.count>=3 else {return false}
            let outline=CGMutablePath()
            outline.addLines(between:points)
            outline.closeSubpath()
            guard outline.boundingBoxOfPath.intersects(bounds) else {return false}
            ctx.addPath(outline)
            painted=true
            return true
        }
        func fill(_ polygon:[CGPoint],_ color:CGColor) {
            guard shape(polygon) else {return}
            ctx.setFillColor(color)
            ctx.fillPath()
        }

        let layers=settings.layers
        let visible=settings.showWhileInactive ? 1:frame.lighting.visibility
        let path=RoadVertex.ordered(model.lines["position0"] ?? [],acceleration:model.accelerations)
        if visible>0.01 {
            for edges in [false,true] where layers.contains(edges ? .edges:.lanes) {
                for i in 0..<8 {
                    guard let line=model.lines[(edges ? "roadEdges":"laneLines")+String(i)],
                          let style=LanePaint.make(model:model,lighting:frame.lighting,index:i,edge:edges,
                                                   retainInactive:settings.showWhileInactive) else {continue}
                    let points=RoadVertex.clipped(RoadVertex.ordered(line),to:model.horizon)
                    fill(projection.strip(points,halfWidth:style.halfWidth,lane:true),style.tint.color)
                }
            }
            if layers.contains(.path) {
                // On a crest keep the forward envelope rather than folding
                // the ribbon back over the road as sample depth increases.
                var lastY=Double.infinity
                let limit=model.pathLimit(lead:frame.selected.first(where:\.primary))
                let route=RoadVertex.clipped(path,to:limit).filter { v in
                    guard let p=lens.pixel(SIMD3(v.x,v.y-0.9,v.z)) else {return false}
                    guard p.y<=lastY else {return false}
                    lastY=p.y
                    return true
                }
                if shape(projection.strip(route,halfWidth:0.90,lane:false)) {
                    let gradient=RoadTint.gradient(route,longitudinal:frame.longitudinal) { v in
                        lens.pixel(SIMD3(v.x,v.y-0.9,v.z)).map {1-$0.y/bounds.height}
                    }
                    ctx.saveGState()
                    ctx.setAlpha(visible)
                    if let gradient {
                        ctx.clip()
                        ctx.drawLinearGradient(gradient,start:CGPoint(x:0,y:bounds.height),end:.zero,
                                               options:[.drawsBeforeStartLocation,.drawsAfterEndLocation])
                    } else {
                        ctx.setFillColor(CGColor(gray:1,alpha:30.0/255))
                        ctx.fillPath()
                    }
                    ctx.restoreGState()
                }
            }
        }
        // Mask only the ink, never the captured pixels. Keep near leads and
        // stop bars visible independently of the lane and path display limit.
        if painted,let (near,far)=lens.nearFade(at:roadStart),
           let fade=CGGradient(colorSpace:CGColorSpaceCreateDeviceGray(),
                               colorComponents:[0,1,0,0],locations:[0,1],count:2) {
            ctx.saveGState()
            ctx.setBlendMode(.destinationOut)
            ctx.drawLinearGradient(fade,start:near,end:far,options:[.drawsBeforeStartLocation,.drawsAfterEndLocation])
            ctx.restoreGState()
        }
        try Task.checkCancellation()
        // Stock plan bars are not interchangeable with measured radar leads.
        // In e2e mode the plan can select a different object.
        if layers.contains(.leadBars) {
            for lead in frame.leadBars {
                guard let point=lead.position,lead.strength>0.01 else {continue}
                let points=projection.bar(at:point,edges:(-0.9,0.9),path:path)
                fill(points,CGColor(gray:1,alpha:lead.strength*(0.4+0.4*frame.lighting.visibility)))
            }
        }
        if layers.contains(.stop),let distance=frame.plannedStop,
           let stop=RoadVertex.interpolate(path,at:distance) {
            fill(projection.bar(at:stop,edges:model.stopEdges(at:stop),path:path),
                 CGColor(gray:1,alpha:0.6+0.4*frame.lighting.visibility))
        }

        // The contact stays on the road. Its optional readout sits above
        // the reserved vehicle space and never changes the measured point.
        if !layers.isDisjoint(with:[.primary,.secondary,.traffic]) {
            let scale=bounds.height/540
            ctx.saveGState()
            ctx.scaleBy(x:scale,y:scale)
            let area=CGRect(x:0,y:0,width:bounds.width/scale,height:540)
            var labels=RoadLabels(ctx:ctx,area:area)
            var marks=[(VehiclePath,SensorProjection.VehicleMark)]()
            for vehicle in frame.vehicles(layers) {
                let target=vehicle.target
                guard let road=RoadVertex.interpolate(path,at:target.forward),
                      let mark=projection.vehicleMark(at:SIMD3(target.forward,target.right,road.z),scale:scale) else {continue}
                marks.append((vehicle,mark))
                labels.occupied.append(mark.clearance)
            }
            for (vehicle,mark) in marks {
                let center=mark.center,half=mark.half
                let role=vehicle.target.slot
                let badge=role==1 ? "P":role==2 ? "2":"R?"
                let color=CGColor(gray:role==1 ? 1:role==2 ? 0.92:0.85,alpha:1)
                ctx.saveGState()
                if vehicle.candidate {ctx.setLineDash(phase:0,lengths:[3,3])}
                ctx.setLineCap(.round)
                for stroke in [false,true] {
                    ctx.setLineWidth(stroke ? (role==1 ? 2.5:1.5):4)
                    ctx.setStrokeColor(stroke ? color:CGColor(gray:0,alpha:0.6))
                    ctx.move(to:CGPoint(x:center.x-half,y:center.y))
                    ctx.addLine(to:CGPoint(x:center.x+half,y:center.y))
                    ctx.strokePath()
                }
                ctx.restoreGState()
                painted=true
                let rows=vehicle.caption(layers)
                let caption=rows.isEmpty ? badge : badge+" "+rows.joined(separator:"\n")
                labels.add(caption,above:mark.clearance,color:color,small:vehicle.candidate)
            }
            labels.paint()
            ctx.restoreGState()
        }
        guard painted else {return nil}
        guard let image=ctx.makeImage() else {throw DriveFailure("카메라 그래픽 생성 실패")}
        return image
    }
}
