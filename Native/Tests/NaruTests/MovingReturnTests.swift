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
        let result = MovingReturn.candidates(history: history(acceleration: 2), egoSpeed: 20, excluding: [])
        let candidate = try #require(result.first)
        #expect(result.count == 1)
        #expect(abs(candidate.velocity - 16.6) < 0.001)
        #expect(abs((candidate.relativeAcceleration ?? 100) - 2) < 0.001)
    }

    @Test func stationaryAndShortTracksAreRejected() {
        #expect(MovingReturn.candidates(history: history(relative: -20), egoSpeed: 20, excluding: []).isEmpty)
        #expect(MovingReturn.candidates(history: history(count: 5), egoSpeed: 20, excluding: []).isEmpty)
        #expect(MovingReturn.candidates(history: history(), egoSpeed: .nan, excluding: []).isEmpty)
    }

    @Test func accelerationRequiresLongerHistory() throws {
        let candidate = try #require(MovingReturn.candidates(history: history(count: 12),
                                                             egoSpeed: 20, excluding: []).first)
        #expect(candidate.relativeAcceleration == nil)
    }

    @Test func selectedTrackAndNearbyVisionAreExcluded() throws {
        let frames = history()
        let selected = RadarTarget(slot: 1, track: 42, distance: 20, left: 0, speed: 0)
        #expect(MovingReturn.candidates(history: frames, egoSpeed: 20, excluding: [selected]).isEmpty)
        let current = try #require(frames.last?.targets.first)
        let vision = RadarTarget(slot: 2, track: nil, distance: current.distance,
                                 left: current.left, speed: current.speed)
        #expect(MovingReturn.candidates(history: frames, egoSpeed: 20, excluding: [vision]).isEmpty)
    }

    @Test func discontinuityAndDuplicateIDsAreRejected() throws {
        let frames = history()
        var gap = frames
        let last = try #require(gap.last)
        gap[gap.count - 1] = RadarSample(ns: last.ns + 250_000_000, modelNS: 0, targets: last.targets)
        #expect(MovingReturn.candidates(history: gap, egoSpeed: 20, excluding: []).isEmpty)

        var duplicate = frames
        duplicate[duplicate.count - 1] = RadarSample(ns: last.ns, modelNS: 0, targets: last.targets + last.targets)
        #expect(MovingReturn.candidates(history: duplicate, egoSpeed: 20, excluding: []).isEmpty)

        var jump = frames
        let bad = RadarTarget(slot: 0, track: 42, distance: 65, left: 3, speed: -5)
        jump[jump.count - 1] = RadarSample(ns: last.ns, modelNS: 0, targets: [bad])
        #expect(MovingReturn.candidates(history: jump, egoSpeed: 20, excluding: []).isEmpty)
    }

    @Test func missingReturnAndInvalidCoordinatesDoNotBridge() throws {
        var frames = history()
        let index = frames.count - 3
        let t = frames[index].ns
        frames[index] = RadarSample(ns: t, modelNS: 0, targets: [])
        #expect(MovingReturn.candidates(history: frames, egoSpeed: 20, excluding: []).isEmpty)
        let last = try #require(frames.last)
        let invalid = RadarTarget(slot: 0, track: 42, distance: .nan, left: 0, speed: -5)
        frames[frames.count - 1] = RadarSample(ns: last.ns, modelNS: 0, targets: [invalid])
        #expect(MovingReturn.candidates(history: frames, egoSpeed: 20, excluding: []).isEmpty)
    }
}
