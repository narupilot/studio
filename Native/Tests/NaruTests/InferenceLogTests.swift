import Foundation
import Testing
@testable import Naru

struct InferenceLogTests {
    private func read(model: Bool = true) throws -> (SegmentSlice, DriveData) {
        let url = Bundle.module.resourceURL!.appendingPathComponent("Fixtures/inference.zst")
        let file = SourceFile(url: url, segment: 0, name: "rlog.zst")
        let demand = StreamDemand(model: model)
        let slice = try LogStream(file: file, origin: nil, demand: demand, dbc: nil).read()
        let drive = try DriveData(plan: RoutePlan([file]), slices: [slice], exact: true)
        return (slice, drive)
    }

    @Test func leadsAndRadarRemainDistinct() throws {
        let (slice, drive) = try read()
        let model = try #require(slice.models.first)
        #expect(model.roadID == 101 && model.wideID == 202)
        #expect(model.leads.map(\.slot) == [0, 1, 2, 3, 5])
        #expect(model.leads.last?.points.count == 2)
        #expect(model.leads[0].points == [SIMD3<Float>(10, 0, 0), SIMD3<Float>(11, 0.25, 1), SIMD3<Float>(12, 0.5, 2)])
        let frame = drive.inference(at: 0.05)
        #expect(frame.selected.map(\.slot) == [1, 2])
        #expect(frame.selected.map(\.track) == [7, 8])
        #expect(frame.otherTracks.map(\.track) == [9])
        let first = try #require(frame.selected.first)
        #expect(first.forward == 21.52 && first.right == -1 && first.primary)
        #expect(frame.roadSensor == 1 && frame.wideSensor == 2)
        let calibration = try #require(frame.calibration)
        #expect(abs(calibration.height - 1.4) < 1e-5 && calibration.wideRotation != nil)
    }

    @Test func stylingAndAccelerationReadFromOriginalEvents() throws {
        let (_,drive)=try read()
        let frame=drive.inference(at:0.05)
        let model=try #require(frame.model)
        #expect(model.laneProbabilities == [0.2,0.95,0.15,0.8])
        #expect(model.edgeDeviations == [0.3,0.4])
        #expect(model.accelerations == [1,0,-1])
        #expect(model.leads[0].accelerations == [-1,0,1])
        #expect(model.stopDistance==11)
        #expect(frame.longitudinal==true && frame.lighting.known)
        #expect(frame.lighting.steering>0.8)
        let first=try #require(frame.vehicles([.primary]).first)
        #expect(first.relativeAcceleration == -1.25)
        #expect(first.estimated)
        // No motion history here. Do not invent a straight course.
        #expect(first.course==nil && first.path.isEmpty)
        #expect(drive.inference(at:0.099).ego == nil)
    }

    @Test func invalidEventsClearPreviousMeasurements() throws {
        let (slice, drive) = try read()
        #expect(slice.perception.calibration.count == 2)
        #expect(drive.inference(at: 0.059).calibration != nil)
        #expect(drive.inference(at: 0.061).calibration == nil)
        #expect(drive.inference(at: 0.071).selected.isEmpty)
        #expect(drive.inference(at: 0.081).model?.leads.isEmpty == true)
        #expect(drive.inference(at: 0.091).otherTracks.isEmpty)
    }

    @Test func cameraMatchesUseFrameIDsAndRejectUnknownIDs() throws {
        let (_, drive) = try read()
        let road = FrameStamp(source: "Road", segment: 0, ordinal: 0, t: 0.02, frameID: 101,
                              captureNS: 10_020_000_000)
        let wide = FrameStamp(source: "Wide", segment: 0, ordinal: 0, t: 0.02, frameID: 202,
                              captureNS: 10_020_000_000)
        for camera in [road, wide] {
            let frame = drive.inference(at: 0.02, camera: camera)
            #expect(frame.matchedFrame && frame.model?.ns == 10_030_000_000)
            #expect(frame.selected.map(\.slot) == [1, 2])
        }
        let unknown = FrameStamp(source: "Road", segment: 0, ordinal: 0, t: 0.02, frameID: 999,
                                 captureNS: 10_020_000_000)
        #expect(!drive.inference(at: 0.02, camera: unknown).matchedFrame)
    }

    @Test func modelDemandIsRequired() throws {
        let (slice, _) = try read(model: false)
        #expect(slice.models.isEmpty)
        #expect(slice.perception.motion.isEmpty && slice.perception.steering.isEmpty)
        #expect(slice.perception.rotation.isEmpty)
        #expect(slice.perception.status.isEmpty && slice.info["longitudinal"] == nil)
        #expect(slice.perception.selected.isEmpty && slice.perception.returns.isEmpty)
        #expect(slice.perception.calibration.isEmpty)
        #expect(slice.info["roadSensor"] == nil && slice.info["wideSensor"] == nil)
    }
}
