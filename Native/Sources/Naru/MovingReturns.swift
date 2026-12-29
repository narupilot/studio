import Foundation

/// A persistent, moving radar return. This is an unclassified candidate, not a
/// confirmed vehicle. Velocity is estimated absolute longitudinal speed (m/s);
/// relativeAcceleration is the fitted rate of change of radar vRel (m/s²).
struct MovingReturn: Sendable {
    let target: RadarTarget
    let velocity: Double
    let relativeAcceleration: Double?

    static func candidates(history: [RadarSample], egoSpeed: Double,
                           excluding: [RadarTarget]) -> [MovingReturn] {
        guard egoSpeed.isFinite, egoSpeed >= 0, egoSpeed <= 70,
              let latest = history.last, latest.ns >= 0,
              latest.targets.count <= 512 else { return [] }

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
        guard frames.count >= 5 else { return [] }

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

        var results = [MovingReturn]()
        for (id, current) in maps[0] {
            guard usable(current), !overlapsSelection(current) else { continue }
            let velocity = egoSpeed + Double(current.speed)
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

            // Least-squares slope of relative speed. The fit also provides a
            // consistency check against a persistent but noisy reflector.
            let n = Double(observations.count)
            let mt = observations.reduce(0) { $0 + $1.time } / n
            let mv = observations.reduce(0) { $0 + Double($1.target.speed) } / n
            let denom = observations.reduce(0) { $0 + pow($1.time - mt, 2) }
            guard denom > 1e-6 else { continue }
            let slope = observations.reduce(0) {
                $0 + ($1.time - mt) * (Double($1.target.speed) - mv)
            } / denom
            guard slope.isFinite, abs(slope) <= 8 else { continue }
            let error = sqrt(observations.reduce(0) {
                let residual = Double($1.target.speed) - (mv + slope * ($1.time - mt))
                return $0 + residual * residual
            } / n)
            guard error <= 1 else { continue }
            // A longer, clean fit is required before displaying acceleration.
            let acceleration: Double? = -first.time >= 0.65 && error <= 0.6 ? slope : nil
            results.append(MovingReturn(target: current, velocity: velocity,
                                        relativeAcceleration: acceleration))
        }
        return Array(results.sorted {
            if $0.target.distance != $1.target.distance { return $0.target.distance < $1.target.distance }
            return ($0.target.track ?? 0) < ($1.target.track ?? 0)
        }.prefix(12))
    }
}
