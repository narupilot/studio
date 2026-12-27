import Testing
import CoreMedia
@testable import Naru

@Suite @MainActor struct TimelineTests {
    @Test func axisRoundTrips() {
        let axis = TimeAxis(range: 100...200, width: 800)
        #expect(axis.x(125) == 200)
        #expect(axis.time(600) == 175)
        #expect(axis.time(axis.x(137.5)) == 137.5)
        #expect(TimeAxis(range: 2...2, width: 100).x(2) == 0)
        #expect(TimeAxis(range: 2...5, width: 0).time(12) == 2)
    }

    @Test func seekAndFrames() {
        let clock = RouteClock()
        clock.reset(10)
        clock.seek(-1)
        #expect(clock.time == 0)
        clock.step(1)
        #expect(clock.time == 0.05)
        clock.step(20)
        #expect(abs(clock.time - 1.05) < 0.0001)
        clock.seek(99)
        #expect(clock.time == 10)
        clock.toggle()
        #expect(clock.time == 0)
        clock.advanceFrame()
        #expect(clock.time == 0.05)
        clock.pause()
        #expect(!clock.playing)
    }

    @Test func independentRangesAndLoop() {
        let clock = RouteClock()
        clock.reset(20)
        clock.setRange(.analysis, 3...8)
        clock.copyRange(from: .analysis, to: .output)
        clock.setRange(.analysis, 4...9)
        #expect(clock.output == 3...8)
        clock.copyRange(from: .output, to: .loop)
        clock.seek(7.98)
        clock.toggle()
        clock.advanceFrame()
        #expect(clock.time == 3)
        clock.pause()
        clock.setRange(.loop, nil)
        #expect(clock.loop == nil)
    }

    @Test func oneMediaClockSurvivesJumpsRateChangesAndLoops() throws {
        let clock=RouteClock()
        clock.reset(3600)
        let base=try #require(clock.mediaTimebase)
        let initial=clock.discontinuity
        clock.seek(89.375)
        #expect(clock.discontinuity != initial)
        #expect(abs(CMTimebaseGetTime(base).seconds-89.375)<0.000001)
        #expect(CMTimebaseGetRate(base)==0)
        clock.toggle()
        #expect(CMTimebaseGetRate(base)==1)
        clock.playbackRate=2
        #expect(CMTimebaseGetRate(base)==2)
        let sameRun=clock.discontinuity
        clock.advanceFrame(elapsed:0.01)
        #expect(clock.discontinuity==sameRun)
        clock.setRange(.loop,88...89.4)
        clock.advanceFrame(elapsed:0.02)
        #expect(clock.discontinuity != sameRun)
        clock.pause()
        #expect(clock.time==88)
        #expect(CMTimebaseGetRate(base)==0)
        #expect(abs(CMTimebaseGetTime(base).seconds-clock.time)<0.000001)
        clock.seek(6.5)
        #expect(abs(CMTimebaseGetTime(base).seconds-6.5)<0.000001)
    }

    @Test func navigationClampsAndFits() {
        let clock = RouteClock()
        clock.reset(100)
        clock.seek(50)
        clock.zoom(2)
        #expect(clock.viewport == 25...75)
        clock.pan(100)
        #expect(clock.viewport == 50...100)
        clock.pan(-200)
        #expect(clock.viewport == 0...50)
        clock.setRange(.analysis, 20...40)
        clock.fitSelection()
        #expect(abs(clock.viewport.lowerBound - 18.4) < 0.0001)
        #expect(abs(clock.viewport.upperBound - 41.6) < 0.0001)
        clock.fit()
        #expect(clock.viewport == 0...100)
    }

    @Test func markersAndTracks() {
        let clock = RouteClock()
        clock.seek(4)
        clock.mark()
        let id = clock.markers[0].id
        clock.addMarker(at: 1)
        clock.moveMarker(id, to: 0.5)
        #expect(clock.markers.map(\.time) == [0.5, 1])
        clock.deleteMarker(id)
        #expect(clock.markers.count == 1)
        clock.reorder(.motion, to: 0)
        #expect(clock.tracks.first == .motion)
        #expect(RouteClock.speedGap == 226.8...244.8)
        clock.reset(0)
        #expect(clock.markers.isEmpty)
        #expect(clock.viewport == 0...0)
    }
}
