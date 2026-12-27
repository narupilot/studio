import Foundation
import XCTest
@testable import Naru

final class DBCTests: XCTestCase {
    private func dbc(_ text: String) throws -> DBC {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".dbc")
        try text.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        return try DBC(url: url)
    }

    func testEndianSignedScalingAndRequestedPaths() throws {
        let db = try dbc("""
        BO_ 2147483939 Test: 4 ECU
         SG_ Little : 0|12@1- (0.5,-1) [-100|100] "m/s" ECU
         SG_ Big : 23|12@0+ (2,1) [0|100] "deg" ECU
         SG_ TooLong : 32|8@1+ (1,0) [0|255] "" ECU
        """)
        let packet = CANPacket(t: 1, sent: false, bus: 2, address: 0x123, data: Data([0xFE, 0x0F, 0xAB, 0xC0]))
        var values: [String: Double] = [:]
        db.decode(packet, requested: ["can.2.Test.Little", "can.2.Test.Big", "can.2.Test.TooLong"]) { values[$0] = $1 }
        XCTAssertEqual(values["can.2.Test.Little"], -2)
        XCTAssertEqual(values["can.2.Test.Big"], 5497)
        XCTAssertNil(values["can.2.Test.TooLong"])
        XCTAssertEqual(db.paths(for: packet)["can.2.Test.Little"], "m/s")
        var count = 0
        db.decode(packet, requested: ["sendcan.2.Test.Little"]) { _, _ in count += 1 }
        XCTAssertEqual(count, 0)
    }

    func testMultiplexRangesAndDirection() throws {
        let db = try dbc("""
        BO_ 42 Mux: 3 ECU
         SG_ Selector M : 0|4@1+ (1,0) [0|15] "" ECU
         SG_ Simple m1 : 8|8@1+ (1,0) [0|255] "" ECU
         SG_ Range m2 : 16|8@1+ (1,0) [0|255] "V" ECU
        SG_MUL_VAL_ 42 Range Selector 2-4, 7-9;
        """)
        func values(_ selector: UInt8) -> [String: Double] {
            let packet = CANPacket(t: 0, sent: true, bus: 0, address: 42, data: Data([selector, 10, 20]))
            var result: [String: Double] = [:]
            db.decode(packet, requested: ["sendcan.0.Mux.Selector", "sendcan.0.Mux.Simple", "sendcan.0.Mux.Range"]) { result[$0] = $1 }
            XCTAssertEqual(db.paths(for: packet)["sendcan.0.Mux.Range"], "V")
            return result
        }
        XCTAssertEqual(values(1)["sendcan.0.Mux.Simple"], 10)
        XCTAssertNil(values(1)["sendcan.0.Mux.Range"])
        XCTAssertEqual(values(8)["sendcan.0.Mux.Range"], 20)
        XCTAssertNil(values(5)["sendcan.0.Mux.Range"])
    }

    func testFloatAndTruncation() throws {
        let db = try dbc("""
        BO_ 1 Float: 4 ECU
         SG_ F : 0|32@1+ (2,1) [0|0] "" ECU
        SIG_VALTYPE_ 1 F : 1;
        """)
        var result: [Double] = []
        for data in [Data([0, 0, 0xC0, 0x3F]), Data([0, 0]), Data([0, 0, 0xC0, 0x7F])] {
            db.decode(CANPacket(t: 0, sent: false, bus: 0, address: 1, data: data), requested: ["can.0.Float.F"]) { _, v in result.append(v) }
        }
        XCTAssertEqual(result, [4])
    }
}
