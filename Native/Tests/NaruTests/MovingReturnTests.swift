import Testing
@testable import Naru

struct MovingReturnTests {
    private func history(relative: Float = -5, acceleration: Float = 0,
                         count: Int = 17) -> [RadarSample] {
        (0..<count).map { i in
            let t = Float(i) * 0.05
            let target = RadarTarget(slot: 0, track: 42,
                                     distance: 35 + relative * t + 0.5 * acceleration * t * t,
                                     left: 3, speed: relative + acceleration * t)
            return RadarSample(ns: 1_000_000_000 + Int64(i) * 50_000_000,
                               modelNS: 0, targets: [target])
        }
    }

    @Test func persistentReturnHasEstimatedKinematics() throws {
        let result = RadarTraffic(history: history(acceleration: 2), egoSpeed: { _ in 20 }, excluding: []).others
        let candidate = try #require(result.first)
        #expect(result.count == 1)
        #expect(abs(candidate.velocity - 16.6) < 0.001)
        #expect(abs((candidate.relativeAcceleration ?? 100) - 2) < 0.001)
    }

    @Test func egoBrakingDoesNotColorAConstantSpeedTargetAsAccelerating() throws {
        let frames=history(acceleration:2)
        let track=RadarTraffic(history:frames,egoSpeed:{ ns in
            20-2*Double(ns-1_000_000_000)*1e-9
        },excluding:[])
        let car=try #require(track.others.first)
        #expect(try abs(#require(car.relativeAcceleration)-2)<0.001)
        #expect(try abs(#require(car.acceleration))<0.001)
        let gap=RadarTraffic(history:frames,egoSpeed:{ t in t==1_300_000_000 ? nil:20 },excluding:[])
        #expect(gap.others.first?.relativeAcceleration != nil)
        #expect(gap.others.first?.acceleration==nil)
    }

    @Test func stationaryAndShortTracksAreRejected() {
        #expect(RadarTraffic(history: history(relative: -20), egoSpeed: { _ in 20 }, excluding: []).others.isEmpty)
        #expect(RadarTraffic(history: history(count: 5), egoSpeed: { _ in 20 }, excluding: []).others.isEmpty)
        #expect(RadarTraffic(history: history(), egoSpeed: { _ in .nan }, excluding: []).others.isEmpty)
    }

    @Test func accelerationRequiresLongerHistory() throws {
        let candidate = try #require(RadarTraffic(history: history(count: 12),
                            egoSpeed: { _ in 20 }, excluding: []).others.first)
        #expect(candidate.relativeAcceleration == nil)
    }

    @Test func selectedTrackAndNearbyVisionAreExcluded() throws {
        let frames = history()
        let selected = RadarTarget(slot: 1, track: 42, distance: 20, left: 0, speed: 0)
        #expect(RadarTraffic(history: frames, egoSpeed: { _ in 20 }, excluding: [selected]).others.isEmpty)
        let current = try #require(frames.last?.targets.first)
        let vision = RadarTarget(slot: 2, track: nil, distance: current.distance,
                                 left: current.left, speed: current.speed)
        #expect(RadarTraffic(history: frames, egoSpeed: { _ in 20 }, excluding: [vision]).others.isEmpty)
    }

    @Test func discontinuityAndDuplicateIDsAreRejected() throws {
        let frames = history()
        var gap = frames
        let last = try #require(gap.last)
        gap[gap.count - 1] = RadarSample(ns: last.ns + 250_000_000, modelNS: 0, targets: last.targets)
        #expect(RadarTraffic(history: gap, egoSpeed: { _ in 20 }, excluding: []).others.isEmpty)

        var duplicate = frames
        duplicate[duplicate.count - 1] = RadarSample(ns: last.ns, modelNS: 0, targets: last.targets + last.targets)
        #expect(RadarTraffic(history: duplicate, egoSpeed: { _ in 20 }, excluding: []).others.isEmpty)

        var jump = frames
        let bad = RadarTarget(slot: 0, track: 42, distance: 65, left: 3, speed: -5)
        jump[jump.count - 1] = RadarSample(ns: last.ns, modelNS: 0, targets: [bad])
        #expect(RadarTraffic(history: jump, egoSpeed: { _ in 20 }, excluding: []).others.isEmpty)
    }

    @Test func missingReturnAndInvalidCoordinatesDoNotBridge() throws {
        var frames = history()
        let index = frames.count - 3
        let t = frames[index].ns
        frames[index] = RadarSample(ns: t, modelNS: 0, targets: [])
        #expect(RadarTraffic(history: frames, egoSpeed: { _ in 20 }, excluding: []).others.isEmpty)
        let last = try #require(frames.last)
        let invalid = RadarTarget(slot: 0, track: 42, distance: .nan, left: 0, speed: -5)
        frames[frames.count - 1] = RadarSample(ns: last.ns, modelNS: 0, targets: [invalid])
        #expect(RadarTraffic(history: frames, egoSpeed: { _ in 20 }, excluding: []).others.isEmpty)
    }
}
