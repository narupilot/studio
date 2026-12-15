import Foundation

struct AnalysisPoint: Equatable {
    let t: Double
    let value: Double
}

struct AnalysisStats {
    let count: Int
    let min: Double
    let max: Double
    let mean: Double
    let deviation: Double
}

struct SpectrumPoint {
    let frequency: Double
    let power: Double
}

enum AnalysisTransform: String, CaseIterable, Identifiable {
    case raw = "원본", derivative = "변화율", absolute = "절댓값"
    var id: Self { self }
}

enum AnalysisEngine {
    static func cleaned(_ points: [AnalysisPoint]) -> [AnalysisPoint] {
        points.filter { $0.t.isFinite && $0.value.isFinite }.sorted { $0.t < $1.t }
    }

    static func interval(_ points: [AnalysisPoint]) -> Double {
        let ds = zip(points, points.dropFirst()).map { $1.t - $0.t }.filter { $0 > 0 && $0.isFinite }.sorted()
        return ds.isEmpty ? 0 : ds[ds.count / 2]
    }

    static func transform(_ points: [AnalysisPoint], _ mode: AnalysisTransform) -> [AnalysisPoint] {
        switch mode {
        case .raw: return points
        case .absolute: return points.map { AnalysisPoint(t: $0.t, value: abs($0.value)) }
        case .derivative:
            let gap = interval(points) * 5
            return zip(points, points.dropFirst()).compactMap { a, b in
                let dt = b.t - a.t
                guard dt > 0, dt <= gap else { return nil }
                return AnalysisPoint(t: (a.t + b.t) / 2, value: (b.value - a.value) / dt)
            }
        }
    }

    static func statistics(_ points: [AnalysisPoint]) -> AnalysisStats? {
        guard let first = points.first else { return nil }
        var n = 0, mean = 0.0, m2 = 0.0, lo = first.value, hi = first.value
        for p in points {
            n += 1
            let d = p.value - mean
            mean += d / Double(n)
            m2 += d * (p.value - mean)
            lo = Swift.min(lo, p.value); hi = Swift.max(hi, p.value)
        }
        return AnalysisStats(count: n, min: lo, max: hi, mean: mean,
                             deviation: sqrt(Swift.max(0, m2 / Double(n))))
    }

    private static func interpolate(_ points: [AnalysisPoint], at t: Double, gap: Double) -> Double? {
        guard let first = points.first, let last = points.last, t >= first.t, t <= last.t else { return nil }
        var lo = 0, hi = points.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if points[mid].t < t { lo = mid + 1 } else { hi = mid }
        }
        if lo < points.count && points[lo].t == t { return points[lo].value }
        guard lo > 0, lo < points.count else { return nil }
        let a = points[lo - 1], b = points[lo], dt = b.t - a.t
        guard dt > 0, dt <= gap else { return nil }
        return a.value + (b.value - a.value) * (t - a.t) / dt
    }

    static func correlation(_ a: [AnalysisPoint], _ b: [AnalysisPoint]) -> Double? {
        let gap = interval(b) * 5
        var n = 0.0, mx = 0.0, my = 0.0, xx = 0.0, yy = 0.0, xy = 0.0
        for p in a {
            guard let y = interpolate(b, at: p.t, gap: gap) else { continue }
            n += 1
            let dx = p.value - mx, dy = y - my
            mx += dx / n; my += dy / n
            xx += dx * (p.value - mx); yy += dy * (y - my)
            xy += dx * (y - my)
        }
        guard n >= 3, xx > 0, yy > 0 else { return nil }
        return min(1, max(-1, xy / sqrt(xx * yy)))
    }

    /// Welch PSD using a Hann window and 50 percent overlap. Gaps are excluded.
    static func spectrum(_ points: [AnalysisPoint], size requested: Int = 256) -> [SpectrumPoint] {
        guard points.count >= 8 else { return [] }
        let dt = interval(points)
        guard dt > 0, dt.isFinite, let first = points.first, let last = points.last else { return [] }
        var n = 1
        while n * 2 <= min(requested, points.count) && n < 4096 { n *= 2 }
        guard n >= 8 else { return [] }
        let window = (0..<n).map { 0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(n - 1)) }
        let energy = window.reduce(0) { $0 + $1 * $1 }
        var sums = Array(repeating: 0.0, count: n / 2 + 1), segments = 0
        // Bound resampling work on long recordings while retaining the requested sample rate.
        let total = min(2_000_000, max(0, Int(min(2_000_000, (last.t - first.t) / dt)) + 1))
        guard total >= n else { return [] }
        for start in stride(from: 0, through: total - n, by: n / 2) {
            var real = Array(repeating: 0.0, count: n)
            var valid = true
            for i in 0..<n {
                guard let v = interpolate(points, at: first.t + Double(start + i) * dt, gap: dt * 5) else {
                    valid = false; break
                }
                real[i] = v
            }
            if !valid { continue }
            let mean = real.reduce(0, +) / Double(n)
            for i in 0..<n { real[i] = (real[i] - mean) * window[i] }
            var imaginary = Array(repeating: 0.0, count: n)
            fft(&real, &imaginary)
            for i in 0...n/2 {
                let factor = (i == 0 || i == n/2) ? 1.0 : 2.0
                sums[i] += factor * (real[i] * real[i] + imaginary[i] * imaginary[i]) * dt / energy
            }
            segments += 1
        }
        guard segments > 0 else { return [] }
        return sums.enumerated().map { SpectrumPoint(frequency: Double($0.offset) / (Double(n) * dt), power: $0.element / Double(segments)) }
    }

    private static func fft(_ real: inout [Double], _ imaginary: inout [Double]) {
        let n = real.count
        var j = 0
        for i in 1..<n {
            var bit = n >> 1
            while j & bit != 0 { j ^= bit; bit >>= 1 }
            j ^= bit
            if i < j { real.swapAt(i, j); imaginary.swapAt(i, j) }
        }
        var length = 2
        while length <= n {
            let angle = -2 * Double.pi / Double(length)
            let wr0 = cos(angle), wi0 = sin(angle)
            for start in stride(from: 0, to: n, by: length) {
                var wr = 1.0, wi = 0.0
                for k in 0..<length/2 {
                    let a = start + k, b = a + length/2
                    let tr = wr * real[b] - wi * imaginary[b]
                    let ti = wr * imaginary[b] + wi * real[b]
                    real[b] = real[a] - tr; imaginary[b] = imaginary[a] - ti
                    real[a] += tr; imaginary[a] += ti
                    let next = wr * wr0 - wi * wi0
                    wi = wr * wi0 + wi * wr0; wr = next
                }
            }
            length *= 2
        }
    }
}
