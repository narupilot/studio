import Foundation
import CoreGraphics
import Testing
@testable import Naru

struct CameraCompositionTests {
    private func pixels(_ image:CGImage) throws -> [UInt8] {
        let w=image.width,h=image.height
        let ctx=try #require(CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:4*w,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
        return Array(UnsafeBufferPointer(start:try #require(ctx.data).assumingMemoryBound(to:UInt8.self),count:w*h*4))
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["NARU_GROUND_REPLAY"]=="1"))
    func overlayRetainsFullFieldAndUnaffectedRows() async throws {
        let drive=try await RoutePlan(RoadProjectionTests.replayFiles()).snapshot(at:87.957974,demand:.init(model:true))
        for source in ["Road","Wide"] {
            let t=87.957974
            let stamp=try #require(drive.media.nearestStamp(source,at:t))
            let overlay=CameraOverlay(enabled:true)
            let mask=try CameraInk.render(overlay,drive:drive,stamp:stamp,width:1344,height:760,mount:.zero)
            let maskImage=try #require(mask.image)
            let data=try pixels(maskImage)
            let row=1344*4
            #expect(data.prefix(90*row).allSatisfy{$0==0})
            #expect(data.suffix(200*row).allSatisfy{$0==0})
            let unmasked=try CameraInk.render(overlay,drive:drive,stamp:stamp,width:1344,height:760,mount:.init(roadStart:0))
            let other=try pixels(try #require(unmasked.image))
            #expect(!other.suffix(200*row).allSatisfy{$0==0})
            let item=StudioItem(name:source,path:source,kind:"카메라",width:1920,height:1080,fillCamera:false)
            var projected=item
            projected.cameraOverlay=overlay
            let preview=StudioScene(items:[projected],drive:drive,duration:drive.duration)
            let bare=StudioScene(items:[item],drive:drive,duration:drive.duration)
            let size=CGSize(width:1280,height:720)
            let a=try pixels(await preview.image(at:t,size:size))
            let b=try pixels(await bare.image(at:t,size:size))
            #expect(a != b)
            let band=1280*4*80
            #expect(a.prefix(band)==b.prefix(band) && a.suffix(band)==b.suffix(band))
            // A manual viewport change is allowed. Projection changes must
            // still apply only to pixels inside this rotated camera layer.
            projected.rotation=11
            projected.x=960
            projected.y=540
            projected.width=600
            projected.height=340
            projected.cropZoom=1.15
            projected.fillCamera=true
            let layer=StudioScene(items:[projected],drive:drive,duration:drive.duration)
            var changed=layer
            changed.mount=MountAdjustment(pitch:0.55,right:0.12)
            let before=try pixels(await layer.image(at:t,size:size))
            let after=try pixels(await changed.image(at:t,size:size))
            #expect(before != after)
            var outside=0
            for j in stride(from:0,to:after.count,by:4) where after[j] != before[j] {
                let x=j/4%1280,y=j/4/1280
                if !(412...868).contains(x) || !(205...515).contains(y) {outside+=1}
            }
            #expect(outside==0)
        }
    }

    /// Compare only strongly changed pixels. A matching background alone can
    /// never pass this test when graphics are missing or the mounting shifted.
    @Test(.enabled(if:ProcessInfo.processInfo.environment["NARU_GROUND_REPLAY"]=="1"))
    func exportedPixelsAndPresentationTimes() async throws {
        let env=ProcessInfo.processInfo.environment
        let destination=env["NARU_MICI_MOVIE"]
        let demo=destination != nil
        let wide=env["NARU_MICI_WIDE"]=="1"
        let compare=env["NARU_MICI_COMPARE"]=="1"
        let source=wide ? "Wide":"Road"
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:folder)}
        let url=destination.map{URL(fileURLWithPath:$0)} ?? folder.appendingPathComponent("overlay.mp4")
        let frames=demo ? 400:18
        let start=demo ? 69.00798:87.557974
        let height=demo ? 1080:720
        let plan=RoutePlan(try RoadProjectionTests.replayFiles())
        let drive=try await plan.snapshot(at:start,demand:.init(model:true),neighbors:true)
        var overlay=CameraOverlay(enabled:true)
        if wide || compare || !demo || env["NARU_MICI_TELEMETRY"]=="1" {
            overlay.layers.formUnion([.primary,.secondary,.traffic,.labels,.relativeAcceleration])
        }
        let editor=StudioItem(name:"Mici "+source,path:source,kind:"카메라",width:1920,height:1080,
                              fillCamera:false,cameraOverlay:overlay)
        let doc:StudioDocument
        if compare {
            var road=editor
            road.name="Mici Road";road.path="Road"
            road.width=960;road.height=540;road.x=480;road.y=270
            var wide=road
            wide.id=UUID();wide.name="Mici Wide";wide.path="Wide";wide.y=810
            let plane=StudioItem(name:"주행 추론",path:"Road",kind:"카메라",x:1440,y:540,width:960,height:1080,
                                 birdsEye:true,inference:.init(source:.blend,distance:60))
            doc=StudioDocument(items:[road,wide,plane])
        } else {
            doc=StudioDocument(items:[editor])
        }
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.prettyPrinted,.sortedKeys]
        let template=try encoder.encode(doc)
        let roundtrip=try JSONDecoder().decode(StudioDocument.self,from:template)
        #expect(doc==roundtrip)
        let mount=demo ? MountAdjustment.zero : MountAdjustment(roll:0.24,pitch:0.65,right:0.19)
        let scene=StudioScene(items:roundtrip.items,drive:drive,duration:drive.duration,mount:mount)
        var plain=roundtrip.items
        for i in plain.indices {
            if compare {
                // Isolate telemetry from the other graphics in each view.
                plain[i].cameraOverlay?.layers.subtract([.labels,.relativeAcceleration])
                plain[i].inference?.layers.subtract([.labels,.relativeAcceleration])
            } else {plain[i].cameraOverlay=nil}
        }
        let bare=StudioScene(items:plain,drive:drive,duration:drive.duration,mount:mount)
        let settings=StudioMovieSettings(url:url,range:start...(start+Double(frames)/20.0),fps:20,height:height)
        try await StudioMovieExporter.write(scene:scene,settings:settings){_ in}
        let movie=try DriveMedia(files:[SourceFile(url:url,segment:0,name:url.lastPathComponent)],frames:[])
        let outputStream=try #require(movie.coverage.keys.first)
        #expect(movie.coverage.count==1 && movie.times.count==frames)
        #expect(movie.times.enumerated().allSatisfy{abs($0.element-Double($0.offset)/20)<0.0001})
        let checkpoints=demo ? [109,338,370,379,391,399] : [0,6,10,17]
        let size=CGSize(width:settings.width,height:settings.height)
        for index in checkpoints {
            let second=Double(index)/20
            let decoded=try #require(try await movie.frame(outputStream,at:second))
            #expect(decoded.height==height && decoded.width==settings.width)
            let expected=try pixels(await scene.image(at:start+second,size:size))
            let raw=try pixels(await bare.image(at:start+second,size:size))
            let actual=try pixels(decoded)
            var error=0, signal=0, count=0
            var panels=[0,0,0]
            for i in stride(from:0,to:raw.count,by:12) {
                var energy=0
                for j in i..<(i+3) {energy+=abs(Int(expected[j])-Int(raw[j]))}
                if energy<60 {continue}
                count+=1
                if compare {
                    let x=(i/4)%settings.width,y=(i/4)/settings.width
                    panels[x>=settings.width/2 ? 2:(y>=height/2 ? 1:0)]+=1
                }
                signal+=energy
                for j in i..<(i+3) {error+=abs(Int(expected[j])-Int(actual[j]))}
            }
            let relative=Double(error)/Double(max(1,signal))
            print("MICI EXPORT",source,"frame",index,"of",frames,"checked",count,"MAE",Double(error)/Double(max(1,3*count)),"relative",relative)
            #expect(count>75 && relative<0.65)
            if compare {
                print("CAPTION REGIONS",index,panels)
                #expect(panels.allSatisfy{$0>75})
            }
        }
        if demo {try template.write(to:url.deletingPathExtension().appendingPathExtension("json"),options:.withoutOverwriting)}
    }
}
