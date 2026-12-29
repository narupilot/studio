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

    // The recorded fixture contains telemetry only. Add a pair of matching
    // capture announcements, without creating fake media or decoding files.
    @Test func sensorOverlayRequiresExactOriginalAndValidEvidence() throws {
        let (s, original)=try read()
        let cameras=["fcamera.hevc","ecamera.hevc"].map {
            SourceFile(url:URL(fileURLWithPath:"/fixture/"+$0),segment:0,name:$0)
        }
        func window(_ files:[SourceFile], frame:Int=101, time:Int64=10_020_000_000,
                    complete:Bool=true, calibration:[RoadCalibration]?=nil) throws -> DriveData {
            let stamps=[frame,202].enumerated().map {i,id in
                Capture(camera:i,segment:0,ordinal:0,frameID:id,published:time+1,sof:time,eof:time+1)
            }
            var facts=s.perception
            if let calibration {facts.calibration=calibration}
            let input=SegmentSlice(id:0,demand:s.demand,origin:s.origin,startNS:s.startNS,endNS:s.endNS,
                                   complete:complete,info:s.info,units:[:],samples:[:],captures:stamps,
                                   gps:[],packets:[],models:s.models,perception:facts)
            return try DriveData(plan:original.plan,slices:[input],focus:0,exact:true,mediaFiles:files)
        }
        let d=try window(cameras)
        let config=CameraOverlay(enabled:true,layers:[.path],showWhileInactive:true)
        func render(_ data:DriveData, _ camera:String="Road", _ options:CameraOverlay?=nil) throws -> CameraInk {
            let stamp=try #require(data.media.nearestStamp(camera,at:0.020))
            return try CameraInk.render(options ?? config,drive:data,stamp:stamp,width:1928,height:1208,mount:.zero)
        }
        for camera in ["Road","Wide"] {
            let result=try render(d,camera)
            #expect(result.image?.width==1928 && result.image?.height==1208)
            #expect(result.modelNS==10_030_000_000 && result.calibrationNS==10_010_000_000)
            #expect(try render(d,camera,.init()).image==nil)
            #expect(try render(d,camera,.init(enabled:true,layers:[])).image==nil)
        }
        let before=try #require(s.perception.calibration.first)
        let noWide=RoadCalibration(ns:before.ns,rotation:before.rotation,wideRotation:nil,height:before.height)
        let one=try window(cameras,calibration:[noWide])
        #expect(try render(one).image != nil)
        #expect(try render(one,"Wide").note?.contains("광각")==true)
        let unknown=try window(cameras,frame:42)
        #expect(try render(unknown).note?.contains("모델")==true)
        let future=RoadCalibration(ns:10_020_000_001,rotation:.zero,wideRotation:.zero,height:1.4)
        let stale=RoadCalibration(ns:8_019_999_999,rotation:.zero,wideRotation:.zero,height:1.4)
        let tooOld=try window(cameras,calibration:[stale,future])
        #expect(try render(tooOld).note?.contains("보정값")==true)
        let waiting=try window(cameras,complete:false)
        #expect(try render(waiting).note?.contains("준비")==true)
        #expect(!d.preservesProjection(of:waiting,at:0.020,source:"Road"))
        #expect(!d.preservesProjection(of:unknown,at:0.020,source:"Road"))
        #expect(try d.preservesProjection(of:window(cameras),at:0.020,source:"Road"))
        let movie=SourceFile(url:URL(fileURLWithPath:"/fixture/fcamera.mov"),segment:0,name:"fcamera.mov")
        #expect(try render(window([movie])).note?.contains("원본")==true)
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
