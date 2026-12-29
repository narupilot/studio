import Foundation
import simd

enum RoadSource: String, Codable, CaseIterable {
    case diagram, blend, wide, road
    var title: String {
        switch self {
        case .diagram: return "도식"
        case .blend: return "두 카메라"
        case .wide: return "광각"
        case .road: return "협각"
        }
    }
}

enum InferenceLayer: String, Codable, CaseIterable {
    case path, lanes, edges, stop, leadBars, primary, secondary, modelLeads, traffic, forecasts, relativeAcceleration
    case movement, projections, predictions, tracks, labels, grid
    var title: String {
        switch self {
        case .path: return "예측 경로"
        case .lanes: return "차선"
        case .edges: return "도로 경계"
        case .stop: return "정차 예정선"
        case .leadBars: return "순정 선행차 막대"
        case .primary: return "주 선행차"
        case .modelLeads: return "모델 선행차 후보"
        case .traffic: return "레이더 이동체 추정"
        case .forecasts: return "선행차 모델 경로"
        case .movement: return "진행 방향과 가감속"
        case .relativeAcceleration: return "상대가속도"
        case .secondary: return "다른 선행차"
        case .projections: return "레이더 추정 경로 · 최대 2초"
        case .predictions: return "시점별 모델 예측"
        case .tracks: return "레이더 반사점"
        case .labels: return "거리와 확률"
        case .grid: return "거리 눈금"
        }
    }
}

struct InferenceSettings: Codable, Equatable {
    var source: RoadSource = .diagram
    var distance = 40
    // New bird's-eye panels start with the device's recorded model data.
    // Existing user layouts retain their explicit selections.
    var layers: Set<InferenceLayer> = [.path,.lanes,.edges,.stop,.modelLeads,.forecasts,
                                       .movement,.relativeAcceleration,.labels,.grid]
    var showWhileInactive = false
    static let camera = Self(source:.blend,distance:30)
    static let ranges = [10, 15, 20, 30, 40, 60, 100, 150, 200]
    var metres: Double { Double(Self.ranges.contains(distance) ? distance : 60) }
}

// All inference layers and both camera projections share a single metric
// viewport. Never stretch the lateral axis to fill the panel.
struct RoadPlane: Sendable, Equatable {
    let size: CGSize
    let distance: Double
    var scale: Double { size.height / distance }
    func point(forward: Double, right: Double) -> CGPoint {
        CGPoint(x: size.width/2 + right*scale, y:size.height - forward*scale)
    }
    func ground(_ p: CGPoint) -> SIMD2<Double> {
        SIMD2((size.height-p.y)/scale, (p.x-size.width/2)/scale)
    }
}

struct RoadLens: Sendable {
    let sensorSize: CGSize
    let focal: Double
    // Both directions use the same calibrated rays. The ground shader passes
    // (forward, right, 1). The overlay additionally knows height above/below
    // that plane. Normalized coordinates belong to the *entire* sensor.
    let recordedHeight: Double
    private let down: SIMD3<Double>
    let projection: simd_double3x3

    init?(sensor: Int?, wide: Bool, calibration: RoadCalibration, adjustment: MountAdjustment = .zero) {
        let height=calibration.height+adjustment.height
        let rpy=adjustment.orientation(calibration)
        guard calibration.valid, adjustment.valid, height>0, height<10, RoadCalibration.plausible(rpy) else {return nil}
        recordedHeight=calibration.height
        switch sensor {
        case 1, 2: sensorSize=CGSize(width:1928,height:1208); focal=wide ? 567 : 2648
        case 3: sensorSize=CGSize(width:1344,height:760); focal=wide ? 425.25 : 1141.5
        default: return nil
        }
        var rotation = Self.rotation(rpy)
        if wide {
            guard let adjustment=calibration.wideRotation, RoadCalibration.plausible(adjustment) else { return nil }
            rotation = Self.rotation(adjustment) * rotation
        }
        // The lens parameters reflect upstream openpilot camera.py. Wide is
        // a pinhole approximation, not a per-device distortion calibration.
        let u = focal/sensorSize.width, v = focal/sensorSize.height
        let fromDevice = simd_double3x3(rows:[
            SIMD3(0.5,u,0), SIMD3(0.5,0,v), SIMD3(1,0,0)
        ])
        let projected = fromDevice * rotation
        down=projected[2]
        // Express the road origin in calibrated coordinates BEFORE rotation.
        // The same homography is used by the Metal inverse ground lookup.
        let origin=projected * SIMD3(-adjustment.forward,-adjustment.right,height)
        projection=simd_double3x3(columns:(projected[0],projected[1],origin))
    }

    static func rotation(_ rpy: SIMD3<Double>) -> simd_double3x3 {
        let (a,b) = (cos(rpy.x), sin(rpy.x))
        let (c,d) = (cos(rpy.y), sin(rpy.y))
        let (e,f) = (cos(rpy.z), sin(rpy.z))
        return simd_double3x3(rows:[
            SIMD3(e*c, e*d*b-f*a, e*d*a+f*b),
            SIMD3(f*c, f*d*b+e*a, f*d*a-e*b),
            SIMD3(-d, c*b, c*a)
        ])
    }

    /// Origin is the ground beneath the calibrated device. Positive z is
    /// down. Lane/edge samples already contain the nominal camera height.
    func ray(_ point: SIMD3<Double>) -> SIMD3<Double> {
        projection * SIMD3(point.x,point.y,1) + down * point.z
    }
    func pixel(_ point: SIMD3<Double>) -> CGPoint? {
        let p=ray(point)
        guard p.z>0.01, p.x.isFinite,p.y.isFinite,p.z.isFinite else {return nil}
        return CGPoint(x:p.x/p.z*sensorSize.width,y:p.y/p.z*sensorSize.height)
    }

    func coordinate(forward: Double, right: Double) -> SIMD2<Double>? {
        let p = projection * SIMD3(forward,right,1)
        guard p.z > 0, p.x >= 0, p.x < p.z, p.y >= 0, p.y < p.z else { return nil }
        return SIMD2(p.x/p.z, p.y/p.z)
    }

    /// A plane across the road projects to a line, even with an off-axis
    /// mount. Fade perpendicular to that line; don't mask a fixed screen row.
    func nearFade(at distance:Double) -> (CGPoint,CGPoint)? {
        guard distance>0,let near=pixel(SIMD3(distance,0,0)),
              let side=pixel(SIMD3(distance,1,0)),
              let far=pixel(SIMD3(distance+1.25,0,0)) else {return nil}
        let normal=SIMD2(near.y-side.y,side.x-near.x)
        let length=simd_length_squared(normal)
        guard length>0.0001 else {return nil}
        let offset=normal*(simd_dot(normal,SIMD2(far.x-near.x,far.y-near.y))/length)
        guard simd_length_squared(offset)>0.0001 else {return nil}
        return (near,CGPoint(x:near.x+offset.x,y:near.y+offset.y))
    }

    func accepts(width: Int, height: Int) -> Bool {
        // Never assume a cropped/proxy movie has the full sensor's principal point.
        width == Int(sensorSize.width) && height == Int(sensorSize.height)
    }
}

struct RoadFrames: Sendable, Equatable {
    let road, wide: FrameStamp?
    static let toleranceNS: Int64 = 10_000_000
    var reference: FrameStamp? { road ?? wide }
    var offsetNS: Int64? {
        guard let r=road?.captureNS, let w=wide?.captureNS else { return nil }
        return abs(r-w)
    }

    init(road: FrameStamp?, wide: FrameStamp?, source: RoadSource) {
        func eligible(_ stamp: FrameStamp?, _ name: String) -> FrameStamp? {
            guard let stamp,stamp.source==name,let ns=stamp.captureNS,ns>0,!stamp.usesMovieTime else { return nil }
            return stamp
        }
        let r = source == .road || source == .blend ? eligible(road,"Road") : nil
        let w = source == .wide || source == .blend ? eligible(wide,"Wide") : nil
        if let r, let w, let t1=r.captureNS, let t2=w.captureNS,
           r.segment != w.segment || abs(t1-t2) > Self.toleranceNS {
            // A single wide exposure is more useful close to the vehicle.
            self.road=nil; self.wide=w
        } else { self.road=r; self.wide=w }
    }

    static func resolve(_ media: DriveMedia, at time: Double, source: RoadSource) -> RoadFrames {
        let road = media.nearestStamp("Road",at:time)
        let wide = media.nearestStamp("Wide",at:time)
        // When available, use the same capture in the log diagram as on
        // the projected background. Changing layers must not shift the leads.
        let pairing:RoadSource=source == .diagram ? .blend:source
        if pairing == .blend, let road, let wide {
            // Around a frame midpoint the nearest samples chosen independently
            // can be one frame apart. Pair by exposure, never by ordinal.
            let matched = media.nearestStamp("Wide",at:road.t)
            return Self(road:road,wide:matched ?? wide,source:pairing)
        }
        return Self(road:road,wide:wide,source:pairing)
    }
}
