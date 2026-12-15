import XCTest
@testable import Naru

final class AnalysisTests: XCTestCase {
    func testSpectrumPeakAndPower() {
        let points = (0..<1024).map { i in
            AnalysisPoint(t: Double(i) / 64, value: sin(2 * .pi * 8 * Double(i) / 64))
        }
        let spectrum = AnalysisEngine.spectrum(points)
        let peak = spectrum.max { $0.power < $1.power }
        XCTAssertEqual(peak?.frequency ?? 0, 8, accuracy: 0.25)
        let power = spectrum.reduce(0) { $0 + $1.power } * 0.25
        XCTAssertEqual(power, 0.5, accuracy: 0.03)
    }

    func testCorrelationAndDerivativeRespectGaps() {
        let a = [0.0, 1, 2, 3, 20, 21].map { AnalysisPoint(t: $0, value: $0 * 2) }
        let b = a.map { AnalysisPoint(t: $0.t, value: -$0.value) }
        XCTAssertEqual(AnalysisEngine.correlation(a, b) ?? 0, -1, accuracy: 0.0001)
        let derivative = AnalysisEngine.transform(a, .derivative)
        XCTAssertEqual(derivative.count, 4)
        XCTAssertTrue(derivative.allSatisfy { abs($0.value - 2) < 0.0001 })
    }

    func testStatisticsAndConstantCorrelation() {
        let points = [1.0, 2, 3].enumerated().map { AnalysisPoint(t: Double($0.offset), value: $0.element) }
        XCTAssertEqual(AnalysisEngine.statistics(points)?.mean ?? 0, 2, accuracy: 0.0001)
        let constant = points.map { AnalysisPoint(t: $0.t, value: 1) }
        XCTAssertNil(AnalysisEngine.correlation(points, constant))
    }
}
