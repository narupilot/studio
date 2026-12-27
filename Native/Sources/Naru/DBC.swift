import Foundation

struct CANPacket: Sendable {
    let t: Double
    let sent: Bool
    let bus: Int
    let address: UInt32
    let data: Data
}

struct DBC: Sendable {
    private struct Signal: Sendable {
        var name: String
        var mux: String?
        var start: Int
        var size: Int
        var little: Bool
        var signed: Bool
        var factor: Double
        var offset: Double
        var unit: String
    }
    private struct Message: Sendable {
        var name: String
        var signals: [Signal] = []
        var byName: [String: Int] = [:]
    }
    private struct Rule: Sendable {
        var selector: String
        var ranges: [ClosedRange<UInt64>]
    }
    private var messages: [UInt32: Message] = [:]
    private var floats: [UInt32: [String: Int]] = [:]
    private var rules: [UInt32: [String: Rule]] = [:]

    init(url: URL) throws {
        guard let size=try url.resourceValues(forKeys:[.fileSizeKey]).fileSize,size<=32*1024*1024 else {
            throw DriveFailure("DBC 파일은 최대 32 MB까지 열 수 있습니다.")
        }
        let content = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        func regex(_ pattern: String) throws -> NSRegularExpression {
            try NSRegularExpression(pattern: pattern)
        }
        let bo = try regex(#"^\s*BO_\s+(\d+)\s+(\w+)\s*:"#)
        let sg = try regex(#"^\s*SG_\s+(\w+)(?:\s+(M|m\d+M?))?\s*:\s*(\d+)\|(\d+)@([01])([+-])\s*\(\s*([^,]+),\s*([^)]+)\)\s*\[[^\]]*\]\s*"([^"]*)""#)
        let mux = try regex(#"^\s*SG_MUL_VAL_\s+(\d+)\s+(\w+)\s+(\w+)\s+([^;]+);"#)
        let fl = try regex(#"^\s*SIG_VALTYPE_\s+(\d+)\s+(\w+)\s*:\s*([12])\s*;"#)
        func groups(_ re: NSRegularExpression, _ line: String) -> [String]? {
            let s = line as NSString
            guard let match = re.firstMatch(in: line, range: NSRange(location: 0, length: s.length)) else { return nil }
            return (0..<match.numberOfRanges).map {
                let range = match.range(at: $0)
                return range.location == NSNotFound ? "" : s.substring(with: range).trimmingCharacters(in: .whitespaces)
            }
        }
        func address(_ s: String) -> UInt32? { UInt32(s).map { $0 & 0x1fffffff } }
        var current: UInt32?
        for line in content.components(separatedBy: .newlines) {
            if let g = groups(bo, line), let id = address(g[1]) {
                current = id
                messages[id] = Message(name: g[2])
            } else if let g = groups(sg, line), let id = current,
                      let start = Int(g[3]), let size = Int(g[4]), (1...64).contains(size),
                      let factor = Double(g[7]), let offset = Double(g[8]) {
                let signal = Signal(name: g[1], mux: g[2].isEmpty ? nil : g[2], start: start,
                                    size: size, little: g[5] == "1", signed: g[6] == "-",
                                    factor: factor, offset: offset, unit: g[9])
                let index = messages[id]!.signals.count
                messages[id]!.signals.append(signal)
                messages[id]!.byName[signal.name] = index
            } else if let g = groups(mux, line), let id = address(g[1]) {
                var ranges: [ClosedRange<UInt64>] = []
                for part in g[4].split(separator: ",") {
                    let bounds = part.split(separator: "-").map { $0.trimmingCharacters(in: .whitespaces) }
                    if bounds.count == 2, let lo = UInt64(bounds[0]), let hi = UInt64(bounds[1]), lo <= hi {
                        ranges.append(lo...hi)
                    }
                }
                rules[id, default: [:]][g[2]] = Rule(selector: g[3], ranges: ranges)
            } else if let g = groups(fl, line), let id = address(g[1]), let type = Int(g[3]) {
                floats[id, default: [:]][g[2]] = type
            }
        }
        guard messages.values.contains(where:{!$0.signals.isEmpty}) else {
            throw DriveFailure("이 DBC에서 해석할 수 있는 CAN 신호가 없습니다.")
        }
    }

    private func raw(_ data: Data, _ signal: Signal) -> UInt64? {
        guard signal.start >= 0, signal.start < data.count * 8 else { return nil }
        var value: UInt64 = 0
        var bit = signal.start
        for i in 0..<signal.size {
            guard bit >= 0, bit < data.count * 8 else { return nil }
            let b = UInt64((data[data.startIndex + bit / 8] >> (bit % 8)) & 1)
            if signal.little { value |= b << i; bit += 1 }
            else { value = (value << 1) | b; bit = bit % 8 == 0 ? bit + 15 : bit - 1 }
        }
        return value
    }

    private func active(_ index: Int, message: Message, id: UInt32, data: Data, visited: Set<Int> = []) -> Bool {
        guard !visited.contains(index) else { return false }
        let signal = message.signals[index]
        if let rule = rules[id]?[signal.name] {
            guard let parent = message.byName[rule.selector],
                  active(parent, message: message, id: id, data: data, visited: visited.union([index])),
                  let value = raw(data, message.signals[parent]) else { return false }
            return rule.ranges.contains { $0.contains(value) }
        }
        if let mux = signal.mux, mux.hasPrefix("m") {
            let digits = mux.dropFirst().prefix { $0.isNumber }
            guard let expected = UInt64(digits),
                  let root = message.signals.first(where: { $0.mux == "M" }),
                  let value = raw(data, root) else { return false }
            return value == expected
        }
        return true
    }

    private func number(_ data: Data, signal: Signal, float: Int?) -> Double? {
        guard let bits = raw(data, signal) else { return nil }
        let value: Double
        if let float {
            if float == 1 && signal.size == 32 { value = Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits))) }
            else if float == 2 && signal.size == 64 { value = Double(bitPattern: bits) }
            else { return nil }
        } else if signal.signed {
            let shift = 64 - signal.size
            value = Double(Int64(bitPattern: bits << shift) >> shift)
        } else { value = Double(bits) }
        let scaled = value * signal.factor + signal.offset
        return scaled.isFinite ? scaled : nil
    }

    func decode(_ packet: CANPacket, requested: Set<String>, emit: (String, Double) -> Void) {
        guard let message = messages[packet.address & 0x1fffffff] else { return }
        let prefix = (packet.sent ? "sendcan" : "can") + ".\(packet.bus)." + message.name + "."
        for (i, signal) in message.signals.enumerated() {
            let path = prefix + signal.name
            guard requested.contains(path), active(i, message: message, id: packet.address & 0x1fffffff, data: packet.data),
                  let value = number(packet.data, signal: signal, float: floats[packet.address & 0x1fffffff]?[signal.name]) else { continue }
            emit(path, value)
        }
    }

    func paths(for packet: CANPacket) -> [String: String] {
        guard let message = messages[packet.address & 0x1fffffff] else { return [:] }
        let prefix = (packet.sent ? "sendcan" : "can") + ".\(packet.bus)." + message.name + "."
        var result: [String: String] = [:]
        // Metadata describes every declared branch. Packet values are checked in decode.
        for signal in message.signals {
            result[prefix + signal.name] = signal.unit
        }
        return result
    }
}
