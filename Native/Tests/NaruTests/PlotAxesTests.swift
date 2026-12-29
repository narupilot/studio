import Testing
@testable import Naru

@Suite struct PlotAxesTests {
    @Test func identicalUnitsShareAxesAndUnknownUnitsRemainSeparate() {
        #expect(PlotUnits.key(path: "a", unit: " km/h ") == PlotUnits.key(path: "b", unit: "km/h"))
        #expect(PlotUnits.key(path: "a", unit: "") != PlotUnits.key(path: "b", unit: ""))
        #expect(PlotUnits.key(path: "a", unit: "m") != PlotUnits.key(path: "a", unit: "M"))
    }

    @Test func selectionCanRevealAThirdRestoredUnit() {
        let paths = ["missing", "speed", "target", "angle", "accel"]
        let units = ["missing", "km/h", "km/h", "°", "m/s²"]
        let available: Set<String> = ["speed", "target", "angle", "accel"]
        #expect(PlotUnits.visibleKeys(paths: paths, units: units, selected: nil, available: available)
            == ["unit:km/h", "unit:°"])
        #expect(PlotUnits.visibleKeys(paths: paths, units: units, selected: "accel", available: available)
            == ["unit:km/h", "unit:m/s²"])
    }

    @Test func sharedLimitsIncludeEverySeriesAndComparison() {
        let a = PlotUnits.limits([SamplePoint(t: 0, value: 1), SamplePoint(t: 1, value: 3)])
        let b = PlotUnits.limits([SamplePoint(t: 0, value: -10), SamplePoint(t: 1, value: 50)])
        let shared = PlotUnits.merged(a, b)
        #expect(shared!.contains(-10))
        #expect(shared!.contains(50))
        #expect(PlotUnits.limits([SamplePoint(t: 0, value: .nan)]) == nil)
    }

    @Test func ambiguousLeafNamesAreDistinguished() {
        let fields=["radarState.leadOne.dRel","radarState.leadTwo.dRel","carState.vEgo","modelV2.position.x.0"]
        #expect(fields.map{PlotUnits.name($0,among:fields)}==["leadOne.dRel","leadTwo.dRel","vEgo","position.x.0"])
        #expect(PlotUnits.reading(0.00001) != "0")
        #expect(PlotUnits.reading(.nan)=="—")
    }
    @Test func constantSignalsHaveNonzeroFiniteRange() {
        let limits = PlotUnits.limits([SamplePoint(t: 0, value: 5)])
        #expect(limits!.lowerBound < 5)
        #expect(limits!.upperBound > 5)
        #expect(PlotUnits.merged(nil, nil) == nil)
    }
}
