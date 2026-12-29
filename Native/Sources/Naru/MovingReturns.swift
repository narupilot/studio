import Foundation

/// A persistent, moving radar return. This is an unclassified candidate, not a
/// confirmed vehicle. Velocity is estimated absolute longitudinal speed (m/s);
/// relativeAcceleration is the fitted rate of change of radar vRel (m/s²).
struct MovingReturn: Sendable {
    let target: RadarTarget
    let velocity: Double
    let relativeAcceleration, acceleration: Double?
    let rightSpeed: Double?
}

struct RadarTraffic: Sendable {
    var others=[MovingReturn]()
    var leadMotion=[Int:Double]()

    init(history: [RadarSample], egoSpeed: (Int64) -> Double?,
         excluding: [RadarTarget], turns: [EgoTurn]=[]) {
        guard let latest = history.last, latest.ns >= 0,
              let speed=egoSpeed(latest.ns),(0...70).contains(speed),
              latest.targets.count <= 512 else { return }

        // Work only within the most recent second. A broken or repeated clock
        // terminates the history, as does a large gap in radar publication.
        var frames = [RadarSample]()
        var previous = latest.ns
        for frame in history.suffix(32).reversed() {
            guard frame.ns >= 0, frame.ns <= previous,
                  previous - frame.ns <= 180_000_000,
                  latest.ns - frame.ns <= 1_000_000_000,
                  frame.targets.count <= 512 else { break }
            if !frames.isEmpty && frame.ns == previous { break }
            frames.append(frame)
            previous = frame.ns
        }
        guard frames.count >= 5 else { return }

        // A duplicate ID in any frame is ambiguous. Never bridge missing IDs.
        var maps = [[UInt64: RadarTarget]]()
        for frame in frames {
            var map = [UInt64: RadarTarget]()
            var duplicate = Set<UInt64>()
            for target in frame.targets {
                guard let id = target.track else { continue }
                if map.updateValue(target, forKey: id) != nil { duplicate.insert(id) }
            }
            for id in duplicate { map.removeValue(forKey: id) }
            maps.append(map)
        }

        func usable(_ target: RadarTarget) -> Bool {
            let d = Double(target.distance), y = Double(target.left), v = Double(target.speed)
            return d.isFinite && y.isFinite && v.isFinite &&
                d >= 3 && d <= 80 && abs(y) <= 12 && abs(v) <= 65
        }
        func overlapsSelection(_ target: RadarTarget) -> Bool {
            excluding.contains { selected in
                if let a = target.track, let b = selected.track { return a == b }
                // Vision-only selections have no radar ID. Avoid displaying a
                // second icon at effectively the same measured position.
                return abs(Double(target.distance - selected.distance)) < 2 &&
                    abs(Double(target.left - selected.left)) < 1 &&
                    abs(Double(target.speed - selected.speed)) < 2
            }
        }

        let poses=EgoTurn.align(frames,using:turns)
        let speeds=frames.map{egoSpeed($0.ns)}
        var results = [MovingReturn]()
        for (id, current) in maps[0] {
            guard usable(current) else { continue }
            let velocity = speed + Double(current.speed)
            // Static reflectors move backwards at approximately ego speed.
            guard velocity >= 2.5, velocity <= 55 else { continue }

            var observations = [(time: Double, target: RadarTarget)]()
            var newer = current
            for i in frames.indices {
                guard let point = maps[i][id], usable(point) else { break }
                if i > 0 {
                    let dt = Double(frames[i-1].ns - frames[i].ns) * 1e-9
                    let v0 = Double(point.speed), v1 = Double(newer.speed)
                    let dx = Double(newer.distance - point.distance)
                    let dy = Double(newer.left - point.left)
                    // Reject ID swaps, jumps, lateral flicker and distances
                    // inconsistent with the reported longitudinal velocity.
                    guard dt > 0, dt <= 0.18,
                          abs(v1 - v0) <= 0.8 + 8 * dt,
                          abs(dx - (v0 + v1) * 0.5 * dt) <= 1.0 + 1.5 * dt,
                          abs(dy) <= 0.35 + 4 * dt else { break }
                }
                observations.append((Double(frames[i].ns - latest.ns) * 1e-9, point))
                newer = point
            }
            guard observations.count >= 5, let first = observations.last,
                  -first.time >= 0.45 else { continue }

            let count=observations.count
            let relative=TrackFit(observations,count:count){_,p in Double(p.speed)}
            guard let relative,abs(relative.slope)<=8,relative.rms<=1 else {continue}
            let lateral=TrackFit(observations,count:min(poses.count,count)){i,p in
                poses[i].lateralPosition(p)
            }
            let rightSpeed=lateral.flatMap {
                $0.rms<=0.22 && $0.peak<=0.55 && abs($0.slope)<=min(5,velocity*0.55) ? $0.slope:nil
            }
            if overlapsSelection(current) {
                // Never transfer a heading by proximity or by slot alone.
                if let rightSpeed, let selection=excluding.first(where:{$0.track==id}),
                   abs(current.distance-selection.distance)<2,
                   abs(current.speed-selection.speed)<2,
                   abs(current.left-selection.left)<0.8 {
                    leadMotion[selection.slot]=rightSpeed
                }
                continue
            }
            var aRel:Double?,absolute:Double?
            if -first.time>=0.65 && relative.rms<=0.6 {
                aRel=relative.slope
                let fit=TrackFit(observations,count:count) {i,p in
                    guard let ego=speeds[i],(0...70).contains(ego) else {return nil}
                    return ego+Double(p.speed)
                }
                if let fit, fit.rms<=0.6,abs(fit.slope)<=15 {absolute=fit.slope}
            }
            results.append(MovingReturn(target:current,velocity:velocity,relativeAcceleration:aRel,
                                        acceleration:absolute,rightSpeed:rightSpeed))
        }
        others=Array(results.sorted {
            if $0.target.distance != $1.target.distance { return $0.target.distance < $1.target.distance }
            return ($0.target.track ?? 0) < ($1.target.track ?? 0)
        }.prefix(12))
    }
}
