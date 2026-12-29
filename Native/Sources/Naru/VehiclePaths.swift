import Foundation

/// Absolute positions in the *current* device frame. In particular, vRel
/// must not be used to advance a vehicle along the road in this frame.
struct RoadVertex: Equatable {
    let x,y,z:Double
    var acceleration:Double?
    init(_ x: Double, _ y: Double, _ acceleration: Double? = nil, z:Double = 0) {
        self.x=x;self.y=y;self.z=z
        self.acceleration=acceleration.flatMap{$0.isFinite ? $0:nil}
    }

    static func ordered(_ values:[Float], acceleration:[Float]=[]) -> [RoadVertex] {
        var result=[RoadVertex]()
        result.reserveCapacity(values.count/3)
        for i in 0..<(values.count/3) {
            let x=Double(values[3*i]), y=Double(values[3*i+1])
            let z=Double(values[3*i+2])
            guard abs(x)<2000,abs(y)<2000,abs(z)<2000 else {break}
            guard x>=0 else {continue}
            if let previous=result.last {
                if x<previous.x {break}
                if x==previous.x {continue}
            }
            result.append(RoadVertex(x,y,i<acceleration.count ? Double(acceleration[i]):nil,z:z))
        }
        return result
    }

    static func interpolate(_ points:[RoadVertex], at x:Double) -> RoadVertex? {
        guard let first=points.first,x>=first.x else {return nil}
        if x==first.x {return first}
        for i in points.indices.dropFirst() where x<=points[i].x {
            let a=points[i-1],b=points[i]
            guard b.x>a.x else {return nil}
            let f=(x-a.x)/(b.x-a.x)
            var acceleration:Double?
            if let low=a.acceleration, let high=b.acceleration {acceleration=low+(high-low)*f}
            return RoadVertex(x,a.y+(b.y-a.y)*f,acceleration,z:a.z+(b.z-a.z)*f)
        }
        return nil
    }

    static func clipped(_ points:[RoadVertex], to limit:Double) -> [RoadVertex] {
        var result=Array(points.prefix{$0.x<=limit})
        if let last=result.last,last.x<limit,let end=interpolate(points,at:limit) {result.append(end)}
        return result
    }
}

extension LeadPrediction {
    var vertices:[RoadVertex] {
        var vertices=[RoadVertex]()
        for (i,sample) in points.enumerated() {
            guard sample.x>0, sample.x<2000, abs(sample.y)<2000, sample.z.isFinite,
                  i==0 ? sample.z==0 : sample.z>points[i-1].z else {break}
            if let last=vertices.last,Double(sample.x)<=last.x {break}
            vertices.append(RoadVertex(Double(sample.x),Double(sample.y),
                i<accelerations.count ? Double(accelerations[i]):nil))
        }
        return vertices
    }
}

struct VehiclePath {
    let target: RadarTarget
    let relativeAcceleration: Double?
    let path:[RoadVertex]
    let modelSlot:Int?
    var estimated:Bool { modelSlot == nil }
    var candidate:Bool {target.slot==0}

    // Course of travel in the calibrated plane, not the vehicle's body yaw.
    // A positive angle points to screen right. A missing course has no arrow.
    let course: Double?
    let acceleration: Double?

    init(target:RadarTarget, relative:Double?, velocity:Double?, acceleration:Double?,
         rightSpeed:Double?, prediction:LeadPrediction?) {
        self.target=target
        relativeAcceleration=relative.flatMap{$0.isFinite ? $0:nil}
        let measured=acceleration.flatMap{abs($0)<=15 ? $0:nil}
        if let prediction {
            let points=prediction.vertices
            if points.count>=2 {
                path=points
                modelSlot=prediction.slot
                let dx=points[1].x-points[0].x,dy=points[1].y-points[0].y
                course=dx>=0.25 && abs(dy)<=dx ? atan2(dy,dx):nil
                self.acceleration=points[0].acceleration ?? measured
                return
            }
        }
        modelSlot=nil
        self.acceleration=measured
        // Use absolute longitudinal velocity, never closing speed. Only a
        // continuous, ego-motion compensated track can supply lateral speed.
        guard let velocity, velocity>=2.5,velocity<=85,
              let rightSpeed,abs(rightSpeed)<=min(5,velocity*0.55) else {
            course=nil;path=[];return
        }
        course=atan2(rightSpeed,velocity)
        guard let a=measured else {path=[];return}
        let horizon=a<0 ? min(2,velocity / -a) : 2
        let slope=rightSpeed/velocity
        path=(0...8).map { i in
            let t=Double(i)*horizon/8
            let dx=velocity*t+0.5*a*t*t
            return RoadVertex(target.forward+dx,target.right+dx*slope,a)
        }
    }

    func caption(_ layers:Set<InferenceLayer>) -> [String] {
        var text=[String]()
        if layers.contains(.labels) {text.append(String(format:"%.1f m",target.distance))}
        if layers.contains(.relativeAcceleration),let delta=relativeAcceleration {
            text.append(String(format:"Δa %+.1f m/s²",abs(delta)<0.05 ? 0:delta))
        }
        return text
    }

}

extension InferenceFrame {
    private func prediction(for target:RadarTarget) -> LeadPrediction? {
        guard let model,radar?.modelNS==model.ns,let prediction=model.leads.first(where:{$0.slot==target.slot-1}),
              prediction.probability>=0.5, let start=prediction.points.first else {return nil}
        // An ordinal indicates a hypothesis slot, never a unique vehicle ID.
        // Radar fusion can override that slot with an entirely different car.
        let dx=abs(Double(start.x)-target.forward),dy=abs(Double(start.y)-target.right)
        guard dx<=1.5,dy<=0.65 else {return nil}
        guard !selected.contains(where:{ other in
            other.slot != target.slot && abs(Double(start.x)-other.forward)<=1.5 &&
                abs(Double(start.y)-other.right)<=0.65
        }) else {return nil}
        return prediction
    }

    func vehicles(_ layers:Set<InferenceLayer>) -> [VehiclePath] {
        var vehicles=[VehiclePath]()
        for target in selected where layers.contains(target.primary ? .primary:.secondary) {
            let relative=target.acceleration.flatMap{ a in ego.map{a-$0.acceleration} }
            vehicles.append(VehiclePath(target:target,relative:relative,velocity:target.velocity,
                acceleration:target.acceleration,rightSpeed:leadMotion[target.slot],prediction:prediction(for:target)))
        }
        if layers.contains(.traffic) {
            for candidate in traffic {
                vehicles.append(VehiclePath(target:candidate.target,relative:candidate.relativeAcceleration,
                    velocity:candidate.velocity,acceleration:candidate.acceleration,rightSpeed:candidate.rightSpeed,prediction:nil))
            }
        }
        return vehicles
    }
}
