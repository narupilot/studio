import Foundation
import CoreGraphics

/// Mici uses a 100 ms low-pass for both status and steering and holds
/// driver override through short returns to engaged. Reconstruct from the
/// log, not the wall clock, so reverse seeks give the same colours.
struct RoadLighting: Sendable {
    private(set) var adjacent = SIMD3<Double>(repeating:255)
    private(set) var visibility = 1.0
    private(set) var steering = 0.0   // sign in display coordinates, positive to the left
    private(set) var available = false
    private(set) var known = false

    init(status:[DrivingState] = [], steering:[SteeringSample] = [], now:Int64 = 0) {
        var last:Int64?, overrideNS:Int64?
        for sample in status where sample.ns<=now {
            guard let mode=sample.mode else {last=nil; overrideNS=nil; continue}
            let dt=last.map{sample.ns-$0} ?? 0
            if dt>150_000_000 {last=nil; overrideNS=nil}
            if mode == .override {overrideNS=sample.ns}
            let held=mode == .engaged && overrideNS.map{sample.ns-$0<300_000_000} == true
            let state:DrivingMode=held ? .override : mode
            let goal:SIMD3<Double>
            switch state {
            case .engaged: goal=SIMD3(0,255,64)
            case .override: goal=SIMD3(repeating:255)
            case .disengaged: goal=SIMD3(repeating:200)
            }
            let weight=last == nil ? 1 : Double(dt)/(100_000_000+Double(dt))
            adjacent += (goal-adjacent)*weight
            visibility += ((state == .disengaged ? 0.0:1.0)-visibility)*weight
            available=sample.available
            last=sample.ns
        }
        if let last, now-last<=150_000_000 {
            known=true
        } else {
            available=false; visibility=1; adjacent=SIMD3(repeating:255)
        }
        last=nil
        for sample in steering where sample.ns<=now {
            guard sample.torque.isFinite else {last=nil; continue}
            let dt=last.map{sample.ns-$0} ?? 0
            let weight=last==nil || dt>150_000_000 ? 1 : Double(dt)/(100_000_000+Double(dt))
            self.steering += (-sample.torque-self.steering)*weight
            last=sample.ns
        }
        if last.map({now-$0>150_000_000}) != false {self.steering=0}
    }
}

/// Components use the sRGB 0...255 range, including alpha. Keeping the
/// decisions independent of CGContext also makes them testable numerically.
struct RoadTint: Equatable {
    let rgb: SIMD3<Double>
    let alpha: Double
    var color: CGColor {
        CGColor(red:rgb.x/255,green:rgb.y/255,blue:rgb.z/255,alpha:alpha/255)
    }

    static func acceleration(_ value:Double, fraction:Double) -> RoadTint {
        let h=min(120,max(0,60+35*value))/60
        let s=min(1,abs(value)*1.5), l=0.95-0.33*s
        // HSL restricted to red...yellow...green.
        let chroma=(1-abs(2*l-1))*s
        let base=l-chroma*0.5
        let rgb=SIMD3(min(1,2-h),min(1,h),0)*chroma+SIMD3(repeating:base)
        let opacity=0.4*min(1,max(0,(0.75-fraction)/0.375))
        return RoadTint(rgb:SIMD3(floor(rgb.x*255),floor(rgb.y*255),floor(rgb.z*255)),alpha:floor(255*opacity))
    }

    /// Shared Mici palette. Bird's-eye uses normalized forward distance,
    /// while the camera view evaluates stops at projected sensor rows.
    static func gradient(_ visible: [RoadVertex], longitudinal: Bool?,
                         progress: (RoadVertex) -> Double?) -> CGGradient? {
        var stops=[CGFloat](), colors=[CGColor]()
        if longitudinal == false {
            stops=[0,0.5,1]
            colors=[RoadTint(rgb:SIMD3(13,248,122),alpha:102).color,
                    RoadTint(rgb:SIMD3(114,255,92),alpha:89).color,
                    RoadTint(rgb:SIMD3(114,255,92),alpha:0).color]
        } else if longitudinal == true {
            var index=0
            while index<visible.count {
                let v=visible[index]
                guard let a=v.acceleration else {break}
                guard let fraction=progress(v), (0...1).contains(fraction),
                      stops.last.map({fraction>$0}) ?? true else {index+=1;continue}
                stops.append(fraction)
                colors.append(RoadTint.acceleration(a,fraction:fraction).color)
                index += (index+2<visible.count && visible.count>6) ? 2:1
            }
        }
        guard colors.count>1 else {return nil}
        return CGGradient(colorsSpace:CGColorSpace(name:CGColorSpace.sRGB),colors:colors as CFArray,locations:stops)
    }

    // Blend through the shortest HSV arc to Mici orange (255,115,0).
    // All possible starting colours are a blend of grey and (0,255,64).
    static func torqueColor(_ rgb:SIMD3<Double>, amount:Double) -> SIMD3<Double> {
        let f=min(1,max(0,(amount-0.6)/0.2))
        guard f>0 else {return rgb}
        let range=rgb.y-rgb.x
        let hue=range>0.00001 ? 2+(rgb.z-rgb.x)/range : 0
        let h=hue+(115.0/255-hue)*f
        let saturation=range/rgb.y+(1-range/rgb.y)*f
        let value=rgb.y+(255-rgb.y)*f
        let sector:SIMD3<Double>
        if h<1 {sector=SIMD3(1,h,0)}
        else if h<2 {sector=SIMD3(2-h,1,0)}
        else {sector=SIMD3(0,1,h-2)}
        return sector*(value*saturation)+SIMD3(repeating:value*(1-saturation))
    }
}

struct LanePaint {
    let halfWidth: Double
    let tint: RoadTint

    static func make(model:ModelSample, lighting:RoadLighting, index:Int, edge:Bool,
                     retainInactive:Bool=false) -> LanePaint? {
        let visibility=retainInactive ? 1.0 : lighting.visibility
        guard visibility>0.01,index>=0 else {return nil}
        let probability:Double
        let near:Bool
        let left:Bool
        let width:Double
        if edge {
            guard model.edgeDeviations.indices.contains(index) else {return nil}
            probability=1-Double(model.edgeDeviations[index])
            near=index<2 && model.laneProbabilities.indices.contains(index+1) && model.laneProbabilities[index+1]<0.25
            left=index==0
            width=0.16
        } else {
            guard model.laneProbabilities.indices.contains(index) else {return nil}
            probability=Double(model.laneProbabilities[index])
            near=index==1 || index==2
            left=index<=1
            width=(index==0 ? 0.12:0.16)*min(1,probability)
        }
        guard probability.isFinite,probability>0,probability<=1 else {return nil}
        var rgb=SIMD3<Double>(repeating:255)
        if near {
            rgb=lighting.adjacent
            if lighting.known && (left == (lighting.steering>0)) {
                rgb=RoadTint.torqueColor(rgb,amount:abs(lighting.steering))
            }
        }
        let alpha=floor(min(0.7,probability)*visibility*255)
        guard alpha>0 else {return nil}
        return LanePaint(halfWidth:width,tint:RoadTint(rgb:rgb,alpha:alpha))
    }
}

extension ModelSample {
    var horizon:Double {
        guard let path=lines["position0"],path.count>=3 else {return 100}
        return min(100,max(10,Double(path[path.count-3])))
    }

    func pathLimit(lead:RadarTarget?) -> Double {
        guard let lead,lead.primary else {return horizon}
        let d=Double(lead.distance)*2
        return min(horizon,max(0,d-min(10,d*0.35)))
    }

    var stopDistance: Double? {
        guard let path=lines["position0"],velocities.count*3==path.count,
              let i=velocities.firstIndex(where:{$0<1}) else {return nil}
        if i==0 {return 0}
        let v0=Double(velocities[i-1]),v1=Double(velocities[i])
        guard v0.isFinite,v1.isFinite,v0>v1 else {return nil}
        let x0=Double(path[(i-1)*3]),x1=Double(path[i*3])
        return x0+(x1-x0)*(v0-1)/(v0-v1)
    }
}

/// The white plan bars follow independently of the measured car symbols.
/// Replay enough *past* model steps for the first-order filters to converge.
/// Never ease across a 3 m lateral switch, an invalid record or a time gap.
struct PlanBar: Sendable {
    private(set) var position:RoadVertex?
    private(set) var strength=0.0
    private var last:Int64?

    mutating func update(at ns:Int64, point:RoadVertex?) {
        let delta=last.map{Double(ns-$0)*1e-9} ?? 0
        if delta<=0 || delta>0.15 {position=nil;strength=0}
        let dt=delta>0 && delta<=0.15 ? delta : 0.05
        last=ns
        let present=point.map{$0.x>0 && $0.x<100 && abs($0.y)<100} == true
        strength += ((present ? 1:0)-strength)*dt/(0.1+dt)
        guard present,let point else {
            // The opacity decays on a *valid* message reporting no lead.
            if strength<0.01 {position=nil}
            return
        }
        guard let old=position,abs(old.y-point.y)<=3 else {position=point;return}
        let k=dt/(0.2+dt)
        position=RoadVertex(old.x+k*(point.x-old.x),old.y+k*(point.y-old.y))
    }

    static func leads(_ model:ModelSample,radar:RadarSample,e2e:Bool) -> (RoadVertex?,RoadVertex?) {
        func lead(_ index:Int) -> RoadVertex? {
            if e2e && model.leads.count>=2 {
                guard let value=model.leads.first(where:{$0.slot==index}),value.probability>0.5,
                      let start=value.points.first else {return nil}
                return RoadVertex(Double(start.x),Double(start.y))
            }
            guard let target=radar.targets.first(where:{$0.slot==index+1}) else {return nil}
            return RoadVertex(target.forward,target.right)
        }
        let first=lead(0),second=lead(1)
        if let first,let second,abs(first.x-second.x)<3 {return (first,nil)}
        return (first,second)
    }
}

/// A bounded replay of the planned-stop indicator. Suppress flicker and
/// stop-behind-lead cases. A missing prediction never invents a new location.
enum PlannedStop {
    static func distance(history:[ModelSample], nearestLead:(ModelSample)->Double?) -> Double? {
        var planning=false,behind=false,visible=false
        var plannedWeight=0.0,behindWeight=0.0
        var last:Int64?,distance:Double?
        for sample in history {
            let dt=last.map{Double(sample.ns-$0)*1e-9} ?? 0
            if dt>0.15 {
                planning=false;behind=false;visible=false;distance=nil
                plannedWeight=0;behindWeight=0
            }
            let tick=dt>0.15 ? 0:dt
            if let d=distance,let v=sample.velocities.first,v.isFinite {distance=max(0,d-Double(v)*tick)}
            let stop=sample.stopDistance
            if let stop {
                if visible, let previous=distance {distance=previous+0.3*(stop-previous)}
                else {distance=stop}
            }
            plannedWeight += ((stop != nil ? 1.0:0.0)-plannedWeight)*tick/(0.3+tick)
            planning=plannedWeight>(planning ? 0.2:0.6)
            let near=nearestLead(sample).map{$0 < (distance ?? 0)+1.52+15} == true
            behindWeight += ((near ? 1.0:0.0)-behindWeight)*tick/(0.3+tick)
            behind=behindWeight>(behind ? 0.1:0.6)
            visible=planning && !behind && (visible || distance.map{$0>8 && $0<50} == true)
            last=sample.ns
        }
        guard visible,let distance,distance+1.52<100 else {return nil}
        return distance+1.52
    }
}
