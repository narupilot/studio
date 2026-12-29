import Foundation

/// Units are case sensitive. Unknown units never imply compatibility.
enum PlotUnits {
    static func key(path: String, unit: String) -> String {
        let unit = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        return unit.isEmpty ? "path:\(path)" : "unit:\(unit)"
    }

    /// Keep the selected group visible when restoring a legacy panel with >2 units.
    static func visibleKeys(paths: [String], units: [String], selected: String?, available: Set<String>) -> [String] {
        var keys: [String] = []
        for (index, path) in paths.enumerated() where available.contains(path) && units.indices.contains(index) {
            let key = key(path: path, unit: units[index])
            if !keys.contains(key) { keys.append(key) }
        }
        guard keys.count > 2 else { return keys }
        if let selected, let index = paths.firstIndex(of: selected), units.indices.contains(index) {
            let preferred = key(path: selected, unit: units[index])
            if let index = keys.firstIndex(of: preferred), index >= 2 {
                return [keys[0], preferred]
            }
        }
        return Array(keys.prefix(2))
    }

    /// Retain the shortest unambiguous suffix. "leadOne.dRel" and
    /// "leadTwo.dRel" should never be shown as two identical "dRel" labels.
    static func name(_ path:String, among paths:[String]) -> String {
        let fields=path.split(separator:".")
        guard let leaf=fields.last else {return path}
        var count=Int(leaf)==nil ? 1:min(3,fields.count)
        while count<fields.count {
            let value=fields.suffix(count).joined(separator:".")
            if !paths.contains(where:{$0 != path && ($0==value || $0.hasSuffix("."+value))}) {return value}
            count+=1
        }
        return path
    }
    static func reading(_ number:Double) -> String {
        guard number.isFinite else {return "—"}
        if number == 0 {return "0"}
        if abs(number)>=100_000 || abs(number)<0.001 {return String(format:"%.3g",number)}
        if abs(number)>=1000 {return String(format:"%.0f",number)}
        if abs(number)>=10 {return String(format:"%.2f",number)}
        return String(format:"%.4g",number)
    }

    static func limits(_ points: [SamplePoint]) -> ClosedRange<Double>? {
        var low = Double.infinity, high = -Double.infinity
        for point in points where point.value.isFinite && point.t.isFinite {
            low = min(low, point.value); high = max(high, point.value)
        }
        guard low.isFinite, high.isFinite else { return nil }
        let width = high - low
        let padding = width > 0 ? width*0.12 : (low==0 ? 0.1:max(abs(low)*0.05,low.ulp*8))
        guard (low - padding).isFinite, (high + padding).isFinite else { return nil }
        return (low - padding)...(high + padding)
    }

    static func merged(_ lhs: ClosedRange<Double>?, _ rhs: ClosedRange<Double>?) -> ClosedRange<Double>? {
        guard let lhs else { return rhs }
        guard let rhs else { return lhs }
        return min(lhs.lowerBound, rhs.lowerBound)...max(lhs.upperBound, rhs.upperBound)
    }
}
