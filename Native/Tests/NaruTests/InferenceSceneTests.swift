import AVFoundation
import Foundation
import Metal
import Testing
@testable import Naru

struct InferenceSceneTests {
    @Test @MainActor func oldDocumentsAndLayerEditsRoundTrip() throws {
        let id=UUID().uuidString
        let store=try #require(UserDefaults(suiteName:id))
        defer {store.removePersistentDomain(forName:id)}
        let item=StudioItem(name:"Road",path:"Road",kind:"카메라")
        let original=try JSONEncoder().encode(StudioDocument(items:[item]))
        #expect(!String(decoding:original,as:UTF8.self).contains("birdsEye"))
        let editor=StudioModel(defaults:store)
        try editor.applyTemplate(original)
        #expect(!StudioScene.needsModels(editor.items))
        editor.update(item.id) {
            $0.birdsEye=true
            $0.inference=InferenceSettings(source:.wide,distance:30,layers:[.primary,.path])
        }
        #expect(StudioScene.needsModels(editor.items))
        let edited=editor.items
        editor.undo()
        #expect(editor.items==[item])
        editor.redo()
        #expect(editor.items==edited)
        editor.save()
        #expect(StudioModel(defaults:store).items==edited)
        editor.update(item.id){$0.visible=false}
        #expect(!StudioScene.needsModels(editor.items))
        var camera=BenchPanel(kind:.camera)
        let old=try JSONEncoder().encode(camera)
        let decoded=try JSONDecoder().decode(BenchPanel.self,from:old)
        #expect(!decoded.showsInference)
        #expect(decoded.inferenceSettings.source == .blend)
        camera.inferenceSettings.layers.remove(.primary)
        camera.birdsEye=true
        let stored=try JSONEncoder().encode(camera)
        let result=try JSONDecoder().decode(BenchPanel.self,from:stored)
        #expect(result.showsInference && !result.inferenceSettings.layers.contains(.primary))
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["NARU_GROUND_REPLAY"]=="1"))
    func realOverlaysAndFallbacks() async throws {
        let files=try RoadProjectionTests.replayFiles()
        let t=74.45798
        let all=try await RoutePlan(files).snapshot(at:t,demand:.init(model:true))
        let single=try await RoutePlan(files.filter{$0.name != "ecamera.hevc"}).snapshot(at:t,demand:.init(model:true))
        let first=try await RoutePlan(files).snapshot(at:1.5,demand:.init(model:true))
        try await MediaWorkers.playback.run {
            func paint(_ source:DriveData, _ time:Double, _ layers:Set<InferenceLayer>,_ mode:RoadSource) throws -> RoadPicture {
                try RoadScene(drive:source,time:time,settings:.init(source:mode,distance:40,layers:layers),
                              size:.init(width:600,height:500),scale:1).draw()
            }
            let camera=try #require(all.media.nearestStamp("Road",at:t))
            let scene=all.inference(at:t,camera:camera,movingReturns:true)
            #expect(scene.radar?.ns==429608896627435)
            #expect(scene.tracks?.ns==429608829695031)
            let vehicles=scene.vehicles([.primary,.secondary,.traffic])
            #expect(vehicles.map(\.target.track)==[5286,4952,4773,5906])
            #expect(vehicles.allSatisfy{$0.course != nil && !$0.path.isEmpty})
            let primary=try #require(vehicles.first)
            #expect(try #require(primary.course)<0)
            #expect(try #require(primary.acceleration)>1)
            #expect(primary.caption([.labels,.relativeAcceleration])==["23.4 m","Δa +2.2 m/s²"])
            let second=try #require(vehicles.first{$0.target.slot==2})
            #expect(try #require(second.course)>0)
            #expect(try #require(second.acceleration)<0)
            #expect(try #require(second.relativeAcceleration)>0)
            let crossing=all.inference(at:71.46,camera:all.media.nearestStamp("Road",at:71.46),movingReturns:true)
            let lateral=try #require(crossing.vehicles([.traffic]).first{$0.target.track==5286})
            #expect(try #require(lateral.course)<(-0.02))
            #expect(try #require(lateral.path.last).y<lateral.target.right)
            let blank=try paint(all,t,[],.diagram)
            let base=try #require(blank.image.dataProvider?.data) as Data
            // Inspect actual measurements, rather than requiring a visible
            // road edge when every recorded deviation is greater than 1.
            func check(_ layer:InferenceLayer,at time:Double,with prerequisite:Set<InferenceLayer>=[]) throws {
                let plain=try paint(all,time,prerequisite,.diagram)
                let result=try paint(all,time,prerequisite.union([layer]),.diagram)
                let before=try #require(plain.image.dataProvider?.data) as Data
                let after=try #require(result.image.dataProvider?.data) as Data
                let changed = after != before
                #expect(changed,"Missing overlay \(layer) at \(time)")
            }
            for layer in [InferenceLayer.primary,.secondary,.traffic,.tracks,.grid,.path,.predictions] {
                try check(layer,at:t)
            }
            try check(.lanes,at:87.957974)
            try check(.leadBars,at:87.957974,with:[.primary])
            try check(.forecasts,at:73.957994,with:[.primary])
            try check(.movement,at:t,with:[.primary])
            try check(.projections,at:t,with:[.primary])
            try check(.relativeAcceleration,at:t,with:[.primary])
            try check(.labels,at:t,with:[.primary])
            let noEdges=try paint(all,t,[.edges],.diagram)
            let noEdgesBytes=try #require(noEdges.image.dataProvider?.data) as Data
            #expect(noEdgesBytes==base)
            let labels=try paint(all,t,[.primary,.labels],.diagram)
            let early=try paint(first,1.5,[.lanes],.blend)
            #expect(early.source == .diagram && early.note?.contains("보정값")==true)
            if MTLCreateSystemDefaultDevice() != nil {
                let paired=try paint(all,t,[.primary,.secondary],.blend)
                #expect(paired.source == .blend && paired.modelNS==labels.modelNS && paired.frameID==labels.frameID)
                let one=try paint(single,t,[.lanes],.blend)
                #expect(one.source == .road && one.note != nil)
                let unavailable=try paint(single,t,[.lanes],.wide)
                #expect(unavailable.source == .diagram && unavailable.note != nil)
            }
        }
    }

    // End-to-end test including a file boundary, independently evaluated
    // preview frames and the original, re-opened H.264 movie.
    @Test(.enabled(if:ProcessInfo.processInfo.environment["NARU_GROUND_REPLAY"]=="1"))
    func originalCamerasExport() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else {return}
        let files=try RoadProjectionTests.replayFiles()
        let plan=RoutePlan(files)
        let preview=try await plan.snapshot(at:60.5,demand:.init(paths:["carState.vEgo"],model:true),neighbors:true)
        var overlay=StudioItem(name:"Plane",path:"Road",kind:"카메라",x:1530,y:540,width:720,height:1020)
        overlay.birdsEye=true
        overlay.inference = .camera
        overlay.inference?.distance=40
        let speed=StudioItem(name:"속도",path:"carState.vEgo",x:218,y:949,width:340,height:144,decimals:1)
        let scene=StudioScene(items:[overlay,speed],drive:preview,duration:preview.duration)
        let scratch=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:scratch,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:scratch)}
        let save=ProcessInfo.processInfo.environment["NARU_BIRD_MOVIE"]
        let url=save.map{URL(fileURLWithPath:$0)} ?? scratch.appendingPathComponent("proof.mp4")
        let start=save == nil ? 60.5:58.5
        let count=save == nil ? 24:360
        let settings=StudioMovieSettings(url:url,range:start...(start+Double(count)/20),fps:20,height:720)
        try await StudioMovieExporter.write(scene:scene,settings:settings){_ in}
        let result=try DriveMedia(files:[SourceFile(url:url,segment:0,name:url.lastPathComponent)],frames:[])
        #expect(result.times.count==count)
        #expect(result.times.enumerated().allSatisfy{abs($0.element-Double($0.offset)/20)<0.0001})
        let checkpoints=save==nil ? [0,8,10,23] : [0,48,50,309,319,359]
        for i in checkpoints {
            let at=Double(i)/20
            let expected=try await scene.image(at:start+at,size:CGSize(width:1280,height:720))
            let actual=try #require(try await result.frame("Road",at:at))
            // Compare just the projection, so even a mostly identical road
            // background cannot hide a missing overlay.
            func pixels(_ image:CGImage) throws -> [UInt8] {
                let context=try #require(CGContext(data:nil,width:1280,height:720,bitsPerComponent:8,bytesPerRow:5120,
                    space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(image,in:CGRect(x:0,y:0,width:1280,height:720))
                let ptr=try #require(context.data).assumingMemoryBound(to:UInt8.self)
                var output=[UInt8]()
                for y in stride(from:20,to:700,by:4) {
                    for x in stride(from:780,to:1260,by:4) {
                        let index=5120*y+4*x
                        for c in 0..<3 {output.append(ptr[index+c])}
                    }
                }
                return output
            }
            let a=try pixels(expected),b=try pixels(actual)
            let mae=Double(zip(a,b).reduce(0){$0+abs(Int($1.0)-Int($1.1))})/Double(a.count)
            print("BIRD EXPORT",i,"of",result.times.count,"MAE",mae)
            #expect(mae<12)
        }
    }
}
