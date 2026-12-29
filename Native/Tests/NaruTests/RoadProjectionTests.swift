import Foundation
import Testing
import CoreGraphics
import Metal
@testable import Naru

struct RoadProjectionTests {
    @Test func metricPlaneAndCalibratedLenses() throws {
        for distance in InferenceSettings.ranges {
            let plane=RoadPlane(size:CGSize(width:843,height:502),distance:Double(distance))
            let at=plane.point(forward:8.25,right:-1.81)
            let ground=plane.ground(at)
            #expect(abs(ground.x-8.25)<1e-12 && abs(ground.y+1.81)<1e-12)
            #expect(abs(plane.point(forward:1,right:1).x-plane.size.width/2-plane.scale)<1e-12)
        }
        let calib=RoadCalibration(ns:0,rotation:.zero,wideRotation:.zero,height:1.4)
        let road=try #require(RoadLens(sensor:3,wide:false,calibration:calib))
        let wide=try #require(RoadLens(sensor:3,wide:true,calibration:calib))
        let mid=try #require(road.coordinate(forward:10,right:0))
        #expect(mid.x == 0.5)
        #expect(abs(mid.y - (0.5 + 1141.5*1.4/7600))<1e-10)
        #expect(road.coordinate(forward:10,right:7)==nil)
        #expect(wide.coordinate(forward:10,right:7) != nil)
        #expect(road.coordinate(forward:-1,right:0)==nil)
        #expect(road.accepts(width:1344,height:760) && !road.accepts(width:1928,height:1208))
        #expect(RoadLens(sensor:nil,wide:false,calibration:calib)==nil)
        #expect(RoadLens(sensor:4,wide:true,calibration:calib)==nil)
        let noWide=RoadCalibration(ns:0,rotation:.zero,wideRotation:nil,height:1.4)
        #expect(RoadLens(sensor:2,wide:true,calibration:noWide)==nil)
        #expect(RoadLens(sensor:2,wide:false,calibration:noWide)?.focal==2648)
    }

    @Test func neverMixAcrossExposuresOrUnconfirmedMovieTimes() {
        func stamp(_ source:String,_ ns:Int64?,_ segment:Int=0)->FrameStamp {
            FrameStamp(source:source,segment:segment,ordinal:3,t:7,frameID:9,captureNS:ns)
        }
        let road=stamp("Road",100_000_000)
        let wide=stamp("Wide",109_999_999)
        #expect(RoadFrames(road:road,wide:wide,source:.blend).offsetNS == 9_999_999)
        #expect(RoadFrames(road:road,wide:stamp("Wide",110_000_001),source:.blend).road == nil)
        #expect(RoadFrames(road:road,wide:stamp("Wide",100_000_000,1),source:.blend).road == nil)
        #expect(RoadFrames(road:road,wide:stamp("Wide",nil),source:.blend).wide == nil)
        #expect(RoadFrames(road:road,wide:wide,source:.road).wide == nil)
        #expect(RoadFrames(road:road,wide:wide,source:.wide).road == nil)
        #expect(RoadFrames(road:wide,wide:road,source:.blend).reference == nil)
    }

    static func replayFiles() throws -> [SourceFile] {
        let root=URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["NARU_ROUTE"]))
        return (0...2).flatMap { n in ["rlog.zst","fcamera.hevc","ecamera.hevc"].map { name in
            SourceFile(url:root.appendingPathComponent("0000010a--a51155e496--\(n)/\(name)"),segment:n,name:name)
        } }
    }

    // Reference values read independently with pycapnp. Requires the first
    // three segments of the public comma replay, with both original cameras.
    @Test(.enabled(if:ProcessInfo.processInfo.environment["NARU_GROUND_REPLAY"]=="1"))
    func replayFusedTargetsAndPixels() async throws {
        let plan=RoutePlan(try Self.replayFiles())
        let t=74.45798
        let data=try await plan.snapshot(at:t,demand:StreamDemand(model:true))
        let pair=RoadFrames.resolve(data.media,at:t,source:.blend)
        let a=try #require(pair.road), b=try #require(pair.wide)
        #expect(a.frameID==1472 && b.frameID==1472)
        #expect(try #require(pair.offsetNS)<50_000)
        let scene=data.inference(at:t,camera:pair.reference)
        let model=try #require(scene.model)
        #expect(scene.matchedFrame && model.ns==429608888916235)
        #expect(scene.radar?.modelNS==model.ns)
        #expect(model.leads.map(\.offset)==[0,2,4])
        #expect(model.leads.allSatisfy{$0.points.count==6})
        #expect(scene.selected.map(\.track)==[5286,4952])
        let first=try #require(scene.selected.first),second=try #require(scene.selected.last)
        #expect(first.primary && !second.primary)
        #expect(abs(first.distance-23.36)<0.01 && abs(first.right-1.49)<0.01)
        #expect(abs(second.distance-31.13)<0.01 && abs(second.right+2.18)<0.01)
        #expect(!scene.otherTracks.isEmpty && !scene.otherTracks.contains{$0.track==5286 || $0.track==4952})
        let c=try #require(scene.calibration)
        let road=try #require(RoadLens(sensor:scene.roadSensor,wide:false,calibration:c))
        let wide=try #require(RoadLens(sensor:scene.wideSensor,wide:true,calibration:c))
        print("GROUND replay",a.frameID,pair.offsetNS ?? -1,scene.selected.count,scene.otherTracks.count,c.height)
        if MTLCreateSystemDefaultDevice() != nil {
            try await MediaWorkers.playback.run {
                let renderer=try GroundRenderer.shared.get()
                let r=GroundRenderer.Input(buffer:try #require(try data.media.sensorBuffer(a)),lens:road)
                let w=GroundRenderer.Input(buffer:try #require(try data.media.sensorBuffer(b)),lens:wide)
                let plane=RoadPlane(size:CGSize(width:600,height:400),distance:20)
                let both=try renderer.draw(road:r,wide:w,plane:plane)
                let single=try renderer.draw(road:r,wide:nil,plane:plane)
                let sides=try renderer.draw(road:nil,wide:w,plane:plane)
                #expect(both.source == .blend && single.source == .road && sides.source == .wide)
                func pixel(_ result:GroundRenderer.Output, at x:Int, _ y:Int) throws -> [UInt8] {
                    let bytes=try #require(result.image.dataProvider?.data) as Data
                    let i=y*result.image.bytesPerRow+x*4
                    return Array(bytes[i..<i+4])
                }
                let center=try pixel(both,at:300,200), outer=try pixel(both,at:493,200)
                #expect(try center == pixel(single,at:300,200))
                #expect(try outer == pixel(sides,at:493,200))
                #expect(center[3]==255 && outer[3]==255)
                #expect(try pixel(single,at:493,200)[3]==0)
                #expect(try pixel(both,at:300,399)[3]==0)
                print("GROUND Metal",center,outer)
            }
        }
        let last=try await plan.snapshot(at:174.85782,demand:StreamDemand(model:true))
        let sample=last.inference(at:174.85782,camera:last.media.nearestStamp("Road",at:174.85782))
        #expect(sample.radar?.targets.count==2)
        #expect(sample.selected.map(\.track)==[14120])
    }
}
