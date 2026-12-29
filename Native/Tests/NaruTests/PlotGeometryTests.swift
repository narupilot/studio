import SwiftUI
import Testing
@testable import Naru

@Suite struct PlotGeometryTests {
    private func elements(_ path: Path) -> (moves: Int, lines: Int) {
        var moves = 0, lines = 0
        path.forEach { element in
            switch element {
            case .move: moves += 1
            case .line: lines += 1
            default: break
            }
        }
        return (moves, lines)
    }

    @Test func streamedMapReprojectsTheSameSelectionWithItsRoute() throws {
        let a = GPSPoint(t: 0, lat: 35, lon: 120)
        let b = GPSPoint(t: 1, lat: 35, lon: 120.01)
        let c = GPSPoint(t: 2, lat: 35.04, lon: 120.01)
        let first = GPSProjection(primary: [a, b])
        let full = GPSProjection(primary: [a, b, c])
        let selection = 0.25...0.75
        #expect(first.section(selection).boundingRect != full.section(selection).boundingRect)
        let highlight = full.section(selection).boundingRect
        let start = try #require(full.point(at: selection.lowerBound))
        let end = try #require(full.point(at: selection.upperBound))
        #expect(abs(highlight.minX - start.x) < 0.00001)
        #expect(abs(highlight.maxX - end.x) < 0.00001)
        #expect(abs(highlight.minY - start.y) < 0.00001)
        #expect(full.section(0...100) == full.route)
    }

    @Test func partialMapCannotBridgeAMissingSegment() {
        let points = [0.0, 1, 61, 62].map { GPSPoint(t: $0, lat: 35, lon: 120 + $0/1000) }
        let map = GPSProjection(primary: points)
        #expect(map.point(at: 20) == nil)
        #expect(map.section(2...60).isEmpty)
        #expect(elements(map.section(0.5...61.5)).moves == 2)
        let isolated = GPSProjection(primary: [points[1], points[2]])
        #expect(isolated.point(at: 30) == nil)
        #expect(elements(isolated.route).lines == 0)
    }

    @Test func decimatingTwiceNeverInventsMissingSamples() {
        var raw=[SamplePoint]()
        for i in 0...6000 where i<2500 || i>2700 {
            raw.append(SamplePoint(t:Double(i)/100,value:Double(i)))
        }
        let tile=DriveData.reduce(raw[...],in:0...60,pixels:24)
        let detail=DriveData.reduce(tile[...],in:0...60,pixels:16,raw:false)
        #expect(detail.filter(\.startsRun).count==1)
        let path=normalizedSignalPath(detail,range:0...60,limits:0...6000,recordedGaps:true)
        #expect(elements(path).moves==2)
        #expect(elements(path).lines==detail.count-2)
    }

    @Test func signalGapsRemainDisconnected() {
        let points = [0.0, 0.1, 0.2, 8, 8.1, 8.2].map { SamplePoint(t: $0, value: 1) }
        let counts = elements(normalizedSignalPath(points, range: 0...10, limits: 0...2))
        #expect(counts.moves == 2)
        #expect(counts.lines == 4)
    }

    @Test func invalidValuesBreakTheLine() {
        let points = [SamplePoint(t: 0, value: 0), SamplePoint(t: 1, value: 1),
                      SamplePoint(t: 2, value: .nan), SamplePoint(t: 3, value: 1),
                      SamplePoint(t: 4, value: 0)]
        let counts = elements(normalizedSignalPath(points, range: 0...4, limits: 0...1))
        #expect(counts.moves == 2)
        #expect(counts.lines == 2)
    }

    @Test func degenerateAxesHaveNoPath() {
        let points = [SamplePoint(t: 0, value: 1)]
        #expect(normalizedSignalPath(points, range: 0...0, limits: 0...1).isEmpty)
        #expect(normalizedSignalPath(points, range: 0...1, limits: 1...1).isEmpty)
    }
}
