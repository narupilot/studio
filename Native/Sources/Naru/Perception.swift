import Foundation
import simd

// Coordinates for the display are forward/right in metres at the device.
// A radar measurement itself remains relative to the front bumper.
struct LeadPrediction: Sendable, Equatable {
    let slot: Int
    let probability, offset: Float
    let points: [SIMD3<Float>]  // forward, right, seconds. No interpolated samples.
    var accelerations: [Float] = []
    var initialDeviation:SIMD2<Float>?
}

struct RadarTarget: Sendable, Equatable {
    let slot: Int              // 1 and 2 are selections. 0 is an unclassified return.
    let track: UInt64?
    let distance, left, speed: Float // dRel, yRel and vRel
    var velocity: Double? = nil     // vLeadK (absolute longitudinal estimate)
    var acceleration: Double? = nil // aLeadK, not aRel
    var forward: Double { Double(distance) + 1.52 } // openpilot RADAR_TO_CAMERA reference
    var right: Double { -Double(left) }
    var primary: Bool { slot == 1 }
    func duplicates(_ selected: RadarTarget) -> Bool {
        if let id = selected.track, let track { return id == track }
        // Unmatched leadOne and leadTwo often contain slightly different
        // estimates of exactly the same car. Never merge different radar IDs.
        if slot>0 && selected.slot>0 {
            return abs(distance-selected.distance)<2 && abs(left-selected.left)<1 && abs(speed-selected.speed)<2
        }
        return distance == selected.distance && left == selected.left && speed == selected.speed
    }
}

struct RadarSample: Sendable {
    let ns, modelNS: Int64
    let targets: [RadarTarget]
}

struct RoadCalibration: Sendable, Equatable {
    let ns: Int64
    let rotation: SIMD3<Double>
    let wideRotation: SIMD3<Double>?
    let height: Double
    var valid: Bool {
        height.isFinite && height > 0 && height < 10 && Self.plausible(rotation)
    }
    static func plausible(_ euler: SIMD3<Double>) -> Bool {
        // An inverted or sideways camera isn't a usable forward projection.
        [euler.x, euler.y, euler.z].allSatisfy { $0.isFinite && abs($0) < .pi/2 }
    }
}

struct DeviceSpin: Sendable {
    let ns: Int64
    let rate: SIMD3<Double>
    func yaw(_ calibration: RoadCalibration) -> Double {
        // The calibrated camera frame is forward/right/down. Device motion
        // must be rotated *back* from the pitched sensor before taking yaw.
        (RoadLens.rotation(calibration.rotation).transpose * rate).z
    }
}

struct EgoMotion: Sendable {
    let ns: Int64
    let velocity, acceleration: Double
    let braking: Bool
}
enum DrivingMode: Int, Sendable { case disengaged, engaged, override }
struct DrivingState: Sendable {
    let ns: Int64
    let mode: DrivingMode?
    let available: Bool
}
struct SteeringSample: Sendable { let ns:Int64; let torque:Double }
struct PlanningSample: Sendable { let ns:Int64; let e2e:Bool }

struct PerceptionIndex: Sendable {
    var motion = [EgoMotion]()
    var rotation = [DeviceSpin]()
    var status = [DrivingState]()
    var steering = [SteeringSample]()
    var planning = [PlanningSample]()
    var calibration: [RoadCalibration] = []
    var selected: [RadarSample] = []
    var returns: [RadarSample] = []
    private(set) var roadFrames = [Int: Int]()
    private(set) var wideFrames = [Int: Int]()
    private(set) var selectedByModel = [Int64: Int]()

    mutating func index(_ models: [ModelSample]) {
        calibration.sort { $0.ns < $1.ns }
        motion.sort { $0.ns < $1.ns }
        rotation.sort { $0.ns < $1.ns }
        status.sort { $0.ns < $1.ns }
        steering.sort { $0.ns < $1.ns }
        planning.sort { $0.ns < $1.ns }
        selected.sort { $0.ns < $1.ns }
        returns.sort { $0.ns < $1.ns }
        for (i, sample) in models.enumerated() {
            if let id = sample.roadID { roadFrames[id] = roadFrames[id] == nil ? i : -1 }
            if let id = sample.wideID { wideFrames[id] = wideFrames[id] == nil ? i : -1 }
        }
        for (i, sample) in selected.enumerated() where sample.modelNS > 0 {
            selectedByModel[sample.modelNS] = i
        }
    }
}

struct InferenceFrame: Sendable {
    var model: ModelSample?
    var radar: RadarSample?
    var tracks: RadarSample?
    var calibration: RoadCalibration?
    var roadSensor, wideSensor: Int?
    var matchedFrame = false
    var ego: EgoMotion?
    var modelEgo: EgoMotion?  // reference at the model event, independent of radar latency
    var traffic = [MovingReturn]()
    var leadMotion = [Int:Double]()  // rightward m/s, only for validated track associations
    var lighting = RoadLighting()
    var longitudinal: Bool?
    var leadBars = [PlanBar]()
    var plannedStop: Double?

    var selected: [RadarTarget] {
        var result = [RadarTarget]()
        for value in radar?.targets ?? [] where !result.contains(where: { value.duplicates($0) }) {
            result.append(value)
        }
        return result
    }
    var otherTracks: [RadarTarget] {
        let vehicles = selected
        return (tracks?.targets ?? []).filter { point in !vehicles.contains { point.duplicates($0) } }
    }
}

extension DriveData {
    // No forward filling across invalid measurements. Model publication commonly
    // trails the source camera by a frame or more. Resolve its exact frame ID
    // before falling back to publication time for log-only review.
    private func latest<T>(_ key: KeyPath<SegmentSlice, [T]>, at ns: Int64,
                           within age: Int64, date: KeyPath<T, Int64>) -> T? {
        var last: T?
        for slice in slices {
            let records = slice[keyPath: key]
            var l = 0, h = records.count
            while l < h {
                let m = (l+h)/2
                if records[m][keyPath:date] <= ns { l=m+1 } else { h=m }
            }
            guard l > 0 else { continue }
            let value = records[l-1], instant = value[keyPath:date]
            if instant >= ns-age && instant > (last?[keyPath:date] ?? -1) { last = value }
        }
        return last
    }

    // Resolve short causal windows by log time so scrubbing, dropped display
    // frames and offline rendering cannot change a filter's input sequence.
    private func history<T>(_ key: KeyPath<SegmentSlice,[T]>, through ns:Int64,
                            span:Int64, date:KeyPath<T,Int64>) -> [T] {
        var values=[T]()
        for slice in slices {
            let samples=slice[keyPath:key]
            var l=0, h=samples.count
            while l<h {
                let mid=(l+h)/2
                if samples[mid][keyPath:date] < ns-span {l=mid+1} else {h=mid}
            }
            while l<samples.count && samples[l][keyPath:date] <= ns {
                values.append(samples[l]); l+=1
            }
        }
        if slices.count>1 {values.sort{$0[keyPath:date] < $1[keyPath:date]}}
        return values
    }

    func calibration(at ns: Int64) -> RoadCalibration? {
        guard ns >= 0, let sample=latest(\.perception.calibration, at:ns, within:2_000_000_000, date:\.ns),
              sample.valid else {return nil}
        return sample
    }

    // Frame IDs can restart. Require a unique model pass in the short
    // publication window of the original exposure, even across two segments.
    func modelForExposure(_ camera:FrameStamp) -> ModelSample? {
        guard camera.source=="Road" || camera.source=="Wide",!camera.usesMovieTime,
              let ns=camera.captureNS,ns>0 else {return nil}
        var match:ModelSample?
        for slice in slices {
            let lookup=camera.source=="Road" ? slice.perception.roadFrames:slice.perception.wideFrames
            guard let i=lookup[camera.frameID],slice.models.indices.contains(i) else {continue}
            let sample=slice.models[i]
            guard sample.ns>=ns,sample.ns-ns<=500_000_000 else {continue}
            guard match==nil else {return nil}
            match=sample
        }
        return match
    }

    func inference(at time: Double, camera: FrameStamp? = nil, adjustment: MountAdjustment = .zero,
                   movingReturns:Bool = false) -> InferenceFrame {
        var result = InferenceFrame()
        guard time.isFinite, time >= 0, time <= duration, let origin=slices.first?.origin,
              time < Double(Int64.max - origin) * 1e-9 else { return result }
        let ns = camera?.captureNS ?? (origin + Int64((time*1e9).rounded()))
        if let camera {
            result.model=modelForExposure(camera)
            result.matchedFrame=result.model != nil
        }
        for slice in slices {
            if (camera.map { $0.segment == slice.id } ?? (slice.start <= time && time <= slice.end)) {
                result.roadSensor = slice.info["roadSensor"].flatMap(Int.init)
                result.wideSensor = slice.info["wideSensor"].flatMap(Int.init)
                let model=slice.info["longitudinal"]
                let mode=model=="alpha" ? slice.info["alphaLong"] : model
                if mode=="0" || mode=="1" { result.longitudinal=mode=="1" }
            }
        }
        if camera == nil {
            result.model=latest(\.models, at:ns, within:150_000_000, date:\.ns)
        }
        func matchedRadar(_ sample:ModelSample) -> RadarSample? {
            for slice in slices {
                if let i=slice.perception.selectedByModel[sample.ns] {
                    let value=slice.perception.selected[i]
                    if value.ns >= sample.ns, value.ns-sample.ns <= 150_000_000 {return value}
                }
            }
            return nil
        }
        if camera != nil, let model=result.model {result.radar=matchedRadar(model)}
        if result.radar == nil, let value=latest(\.perception.selected, at:ns, within:150_000_000, date:\.ns),
           camera == nil || value.modelNS == 0 {
            result.radar=value
        }
        let displayNS = camera == nil ? ns : (result.model?.ns ?? ns)
        let motionNS = result.radar.flatMap{$0.targets.isEmpty ? nil:$0.ns} ?? displayNS
        if let motion=latest(\.perception.motion,at:motionNS,within:100_000_000,date:\.ns),
           motion.velocity.isFinite && motion.acceleration.isFinite {result.ego=motion}
        if let timestamp=result.model?.ns,
           let motion=latest(\.perception.motion,at:timestamp,within:100_000_000,date:\.ns),
           motion.acceleration.isFinite {result.modelEgo=motion}
        result.lighting=RoadLighting(
            status:history(\.perception.status,through:displayNS,span:1_300_000_000,date:\.ns),
            steering:history(\.perception.steering,through:displayNS,span:1_000_000_000,date:\.ns),
            now:displayNS)
        // For an exact camera → model → radar association use the returns
        // available to that fusion event, not the previous sweep at exposure.
        // Log-only review still observes the playhead as a strict upper bound.
        let sweepNS = result.matchedFrame ? (result.radar?.ns ?? ns) : ns
        result.tracks=latest(\.perception.returns, at:sweepNS, within:180_000_000, date:\.ns)
        if movingReturns, let track=result.tracks, !track.targets.isEmpty {
            func speed(at t:Int64) -> Double? {
                latest(\.perception.motion,at:t,within:100_000_000,date:\.ns)?.velocity
            }
            let turns=history(\.perception.rotation,through:track.ns,span:1_000_000_000,date:\.ns).map { spin -> EgoTurn in
                let yaw=calibration(at:spin.ns).flatMap { sample -> Double? in
                    let rpy=adjustment.orientation(sample)
                    guard adjustment.valid, RoadCalibration.plausible(rpy) else {return nil}
                    return (RoadLens.rotation(rpy).transpose * spin.rate).z
                }
                return EgoTurn(ns:spin.ns,velocity:speed(at:spin.ns) ?? .nan,yaw:yaw ?? .nan)
            }
            let traffic=RadarTraffic(
                history:history(\.perception.returns,through:track.ns,span:900_000_000,date:\.ns),
                egoSpeed:speed(at:),excluding:result.selected,turns:turns)
            result.traffic=traffic.others
            if let radar=result.radar, abs(radar.ns-track.ns)<=180_000_000 {
                result.leadMotion=traffic.leadMotion
            }
        }
        if result.longitudinal==true, let model=result.model, result.radar != nil,
           result.lighting.available || result.ego?.braking == true {
            let window=history(\.models,through:model.ns,span:2_000_000_000,date:\.ns)
            var bars=[PlanBar(),PlanBar()]
            result.plannedStop=PlannedStop.distance(history:window) { sample in
                guard let radar=matchedRadar(sample) else {
                    bars=[PlanBar(),PlanBar()]
                    return nil
                }
                let e2e=latest(\.perception.planning,at:sample.ns,within:150_000_000,date:\.ns)?.e2e == true
                let (one,two)=PlanBar.leads(sample,radar:radar,e2e:e2e)
                bars[0].update(at:sample.ns,point:one)
                bars[1].update(at:sample.ns,point:two)
                return min(one?.x ?? .infinity,two?.x ?? .infinity)
            }
            result.leadBars=bars
        }
        result.calibration=calibration(at:ns)
        return result
    }
}
