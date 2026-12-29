import CoreGraphics
import Foundation

/// Metric geometry for both real video and the log-only ground plane.
/// The stroke of a trajectory is a filled road-width polygon in metres,
/// never a line measured in points or backing pixels.
struct RoadBrush {
    let ctx:CGContext
    let plane:RoadPlane

    private func polygon(_ vertices:[RoadVertex], halfWidth:Double) -> CGPath? {
        guard vertices.count>=2,halfWidth>0 else {return nil}
        let path=CGMutablePath()
        for (i,v) in vertices.enumerated() {
            let point=plane.point(forward:v.x,right:v.y-halfWidth)
            if i==0 {path.move(to:point)} else {path.addLine(to:point)}
        }
        for v in vertices.reversed() {path.addLine(to:plane.point(forward:v.x,right:v.y+halfWidth))}
        path.closeSubpath()
        return path
    }

    func markings(_ model:ModelSample, lighting:RoadLighting, edges:Bool, retain:Bool) {
        for i in 0..<8 {
            guard let points=model.lines[(edges ? "roadEdges":"laneLines")+String(i)],
                  let ink=LanePaint.make(model:model,lighting:lighting,index:i,edge:edges,retainInactive:retain)
            else {continue}
            let clipped=RoadVertex.clipped(RoadVertex.ordered(points),to:min(plane.distance,model.horizon))
            if let shape=polygon(clipped,halfWidth:ink.halfWidth) {
                ctx.addPath(shape);ctx.setFillColor(ink.tint.color);ctx.fillPath()
            }
        }
    }

    func ribbon(_ vertices:[RoadVertex], limit:Double, longitudinal:Bool?, visibility:Double,
                vehicle:Bool=false, estimated:Bool=false) {
        guard visibility>0.01 else {return}
        let visible=RoadVertex.clipped(vertices,to:min(plane.distance,limit))
        guard let shape=polygon(visible,halfWidth:0.90),let first=visible.first else {return}
        let origin=vehicle ? first.x:0
        let span=vehicle ? max(8,plane.distance-origin) : plane.distance
        var stops=[CGFloat](), colors=[CGColor]()
        if longitudinal==false {
            stops=[0,0.5,1]
            colors=[RoadTint(rgb:SIMD3(13,248,122),alpha:102).color,
                    RoadTint(rgb:SIMD3(114,255,92),alpha:89).color,
                    RoadTint(rgb:SIMD3(114,255,92),alpha:0).color]
        } else if longitudinal==true {
            // Use each sample's own X. A fixed time grid would put the
            // braking colour at the wrong distance when speed changes.
            var index=0
            while index<visible.count {
                let v=visible[index]
                guard let a=v.acceleration else {break}
                let progress=min(1,max(0,(v.x-origin)/span))
                if stops.last.map({progress>$0}) ?? true {
                    stops.append(progress)
                    colors.append(RoadTint.acceleration(a,fraction:progress).color)
                }
                index += (index+2<visible.count && visible.count>6) ? 2:1
            }
        }
        ctx.saveGState()
        ctx.setAlpha(visibility)
        ctx.addPath(shape)
        if colors.count>1,let gradient=CGGradient(colorsSpace:CGColorSpace(name:CGColorSpace.sRGB),
            colors:colors as CFArray,locations:stops) {
            ctx.clip()
            ctx.drawLinearGradient(gradient,start:plane.point(forward:origin,right:0),
                end:plane.point(forward:origin+span,right:0),options:[.drawsBeforeStartLocation,.drawsAfterEndLocation])
        } else {
            ctx.setFillColor(CGColor(gray:1,alpha:30.0/255));ctx.fillPath()
        }
        ctx.restoreGState()
        if estimated {
            ctx.saveGState()
            ctx.setLineDash(phase:0,lengths:[4,4])
            ctx.setStrokeColor(CGColor(gray:1,alpha:0.62*visibility));ctx.setLineWidth(1)
            ctx.addPath(shape);ctx.strokePath()
            ctx.restoreGState()
        }
    }

    func bar(at vertex:RoadVertex,left:Double,right:Double,route:[RoadVertex],alpha:Double) {
        guard vertex.x>=0, vertex.x<min(100,plane.distance),left<right else {return}
        let depth=min(10,max(3,min(6,vertex.x*0.25)*plane.scale))/plane.scale
        let close=max(0,vertex.x-depth)
        let farY=RoadVertex.interpolate(route,at:vertex.x)?.y
        let nearY=RoadVertex.interpolate(route,at:close)?.y
        let delta=nearY.flatMap { y in farY.map{y-$0} } ?? 0
        let y=vertex.y+(left+right)/2
        guard let path=polygon([RoadVertex(close,y+delta),RoadVertex(vertex.x,y)],halfWidth:(right-left)/2) else {return}
        ctx.addPath(path);ctx.setFillColor(CGColor(gray:1,alpha:alpha));ctx.fillPath()
    }

    func stop(at distance:Double,model:ModelSample,path:[RoadVertex],visibility:Double) {
        guard let point=RoadVertex.interpolate(path,at:distance) else {return}
        func boundary(_ i:Int,otherwise:Double) -> Double {
            guard model.laneProbabilities.indices.contains(i),model.laneProbabilities[i]>0.5,
                  let line=model.lines["laneLines\(i)"],
                  let edge=RoadVertex.interpolate(RoadVertex.ordered(line),at:distance)
            else {return otherwise}
            return edge.y-point.y
        }
        bar(at:point,left:boundary(1,otherwise:-1.8),right:boundary(2,otherwise:1.8),route:path,alpha:0.6+0.4*visibility)
    }
}

/// The symbol is centred at the measurement. Only rotate it when a path
/// or a compensated track provides a direction of travel. The shape, size
/// and grey tones never encode a vehicle class or change with acceleration.
struct VehicleGlyph {
    let point:CGPoint
    let width:Double
    let role:Int
    let course:Double?
    let acceleration:Double?
    var color:CGColor { CGColor(gray:role==1 ? 1 : role==2 ? 0.92:0.84,alpha:1) }
    var footprint:CGRect {
        let tip=course==nil ? 1.04:1.52
        return CGRect(x:-width*0.54,y:-width*tip,width:width*1.08,height:width*(tip+0.96))
            .applying(CGAffineTransform(rotationAngle:course ?? 0))
            .offsetBy(dx:point.x,dy:point.y)
    }
    var badge:String {role==1 ? "P" : role==2 ? "2" : "R?"}

    init(_ target:RadarTarget,plane:RoadPlane,course:Double?=nil,acceleration:Double?=nil) {
        self.course=course.flatMap{$0.isFinite ? $0:nil}
        self.acceleration=acceleration.flatMap{$0.isFinite ? $0:nil}
        point=plane.point(forward:target.forward,right:target.right)
        width=max(target.slot==0 ? 10:13,min(56,1.8*plane.scale))
        role=target.slot
    }

    // One flat body and a single slightly darker tone for all glazing.
    private static let silhouette:CGPath = {
        let body=CGMutablePath()
        body.move(to:CGPoint(x:-9.5,y:-11))
        body.addCurve(to:CGPoint(x:0,y:-18),control1:CGPoint(x:-9.5,y:-17),control2:CGPoint(x:-6,y:-18))
        body.addCurve(to:CGPoint(x:9.5,y:-11),control1:CGPoint(x:6,y:-18),control2:CGPoint(x:9.5,y:-17))
        body.addLine(to:CGPoint(x:9.5,y:13))
        body.addQuadCurve(to:CGPoint(x:4,y:17.5),control:CGPoint(x:9.5,y:17.5))
        body.addLine(to:CGPoint(x:-4,y:17.5))
        body.addQuadCurve(to:CGPoint(x:-9.5,y:13),control:CGPoint(x:-9.5,y:17.5))
        body.closeSubpath()
        return body.copy()!
    }()
    private static let windows:CGPath = {
        let pane=CGMutablePath()
        pane.move(to:CGPoint(x:-7.8,y:-9))
        pane.addQuadCurve(to:CGPoint(x:7.8,y:-9),control:CGPoint(x:0,y:-11.5))
        pane.addLine(to:CGPoint(x:5.9,y:-3.3))
        pane.addQuadCurve(to:CGPoint(x:-5.9,y:-3.3),control:CGPoint(x:0,y:-4.8))
        pane.closeSubpath()
        pane.move(to:CGPoint(x:-6,y:7.4))
        pane.addLine(to:CGPoint(x:6,y:7.4))
        pane.addLine(to:CGPoint(x:7.6,y:12))
        pane.addQuadCurve(to:CGPoint(x:-7.6,y:12),control:CGPoint(x:0,y:13.2))
        pane.closeSubpath()
        for side in [-1.0,1.0] {
            pane.move(to:CGPoint(x:side*8.3,y:-7))
            pane.addLine(to:CGPoint(x:side*6.8,y:-2.4))
            pane.addLine(to:CGPoint(x:side*6.8,y:6.5))
            pane.addLine(to:CGPoint(x:side*8.3,y:10.5))
            pane.closeSubpath()
        }
        return pane.copy()!
    }()

    func draw(_ ctx:CGContext) {
        ctx.saveGState()
        defer {ctx.restoreGState()}
        ctx.translateBy(x:point.x,y:point.y)
        if let course {ctx.rotate(by:course)}
        ctx.scaleBy(x:width/20,y:width/20)
        if course != nil {
            // A separate course cue leaves the body and glass entirely neutral.
            // Hue follows the same longitudinal acceleration rule as the path.
            let tint=acceleration.map{RoadTint.acceleration($0,fraction:0).rgb} ?? SIMD3(repeating:230)
            ctx.setFillColor(RoadTint(rgb:tint,alpha:245).color)
            ctx.move(to:CGPoint(x:0,y:-29))
            ctx.addLine(to:CGPoint(x:8,y:-20.5))
            ctx.addLine(to:CGPoint(x:0,y:-23.5))
            ctx.addLine(to:CGPoint(x:-8,y:-20.5))
            ctx.closePath();ctx.fillPath()
        }
        let gray:CGFloat=role==1 ? 0.86 : role==2 ? 0.68:0.51
        ctx.setFillColor(CGColor(gray:gray,alpha:1))
        ctx.addPath(Self.silhouette);ctx.fillPath()
        ctx.setFillColor(CGColor(gray:gray-0.155,alpha:1))
        ctx.addPath(Self.windows);ctx.fillPath()
    }
}
