import Testing
import Foundation
import AVFoundation
@testable import Naru

@MainActor struct IntegrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NARU_ROUTE"] != nil))
    func privateRoute() async throws {
        let input=URL(fileURLWithPath:ProcessInfo.processInfo.environment["NARU_ROUTE"]!)
        let scratch=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:scratch)}
        let catalog=CatalogModel(live:true,storageURL:scratch)
        let ids=try await catalog.ingest(input,copy:false)
        let id=try #require(ids.first)
        try await catalog.verify(ids)
        let previewURL=try #require(catalog.videoURL(id))
        let thumbnail=try await CatalogImages.shared.image(previewURL)
        #expect(thumbnail != nil && (thumbnail?.width ?? 0)<=480)
        let files=catalog.files(id)
        let drive=try await DriveLoader.load(files)
        print("REAL files",files.count,"duration",drive.duration,"signals",drive.paths.count,"frames",drive.media.times.count,"GPS",drive.gps.count,"events",drive.metadata["eventCount"] ?? "—")
        #expect(drive.paths.contains("carState.vEgo"))
        let speed=drive.points("carState.vEgo",in:0...drive.duration)
        #expect(!speed.isEmpty)
        let times=drive.media.times
        try #require(times.count>10)
        let middle=times[times.count/2]
        let lazy=RoutePlan(files)
        let timing=try await lazy.snapshot(at:middle,stage:.timing)
        #expect(timing.indexes.isEmpty && timing.pendingSignals)
        #expect(timing.media.nearestStamp("Road",at:middle)?.t == middle)
        let active=try await lazy.snapshot(at:middle,stage:.signals)
        #expect(active.indexes.count==1)
        let interval=(middle-0.25)...(middle+0.25)
        #expect(active.points("carState.vEgo",in:interval)==drive.points("carState.vEgo",in:interval))
        let reopened=try await RoutePlan(files).snapshot(at:middle,stage:.signals)
        #expect(reopened.index==active.index)
        let result=try await Task.detached{
            print("MODEL",drive.model(at:middle).count)
            try await withThrowingTaskGroup(of:Void.self) { group in
                for key in ["Road","Wide","Driver","QCamera"] {
                    group.addTask {
                        let stamp=try #require(drive.media.nearestStamp(key,at:middle))
                        print("TIMING",key,(stamp.t-middle)*1000)
                        #expect(abs(stamp.t-middle)<0.1)
                        let image=try drive.media.frame(key,at:middle)
                        #expect(image != nil)
                    }
                }
                try await group.waitForAll()
            }
            for key in ["Road","Wide","Driver","QCamera"] {
                let frame=try drive.media.frame(key,at:middle)
                print("DECODE",key,frame?.width ?? 0,frame?.height ?? 0)
                #expect(frame != nil)
            }
            print("HARDWARE",drive.media.hardwareAccelerated as Any,"mapping issues",drive.media.issues.count)
            let scene=StudioScene(items:[StudioItem(name:"Speed",path:"carState.vEgo")],drive:drive,duration:drive.duration)
            let signal=speed.map{AnalysisPoint(t:$0.t,value:$0.value)}
            let stats=try #require(AnalysisEngine.statistics(signal))
            #expect(stats.count==signal.count)
            #expect(abs(stats.mean-signal.reduce(0.0){$0+$1.value}/Double(signal.count))<0.00001)
            #expect(!AnalysisEngine.spectrum(signal).isEmpty)
            let full=ProcessInfo.processInfo.environment["NARU_FULL_EXPORT"]=="1"
            let interval=full ? 0...drive.duration : middle...(middle+0.5)
            let preview=try scene.image(at:interval.lowerBound,size:CGSize(width:640,height:360))
            #expect(preview.width==640)
            let output=scratch.appendingPathComponent("movie.mp4")
            try await StudioMovieExporter.write(scene:scene,settings:StudioMovieSettings(url:output,range:interval,fps:20,height:360,codec:full ? .hevc : .h264)){_ in}
            let asset=AVURLAsset(url:output)
            let video=try await asset.loadTracks(withMediaType:.video)
            let track=try #require(video.first)
            let reader=try AVAssetReader(asset:asset)
            let stream=AVAssetReaderTrackOutput(track:track,outputSettings:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA])
            reader.add(stream)
            guard reader.startReading() else{throw DriveFailure("read")}
            var count=0
            while let buffer=stream.copyNextSampleBuffer() {
                guard let pixels=CMSampleBufferGetImageBuffer(buffer) else{continue}
                let pts=CMSampleBufferGetPresentationTimeStamp(buffer).seconds
                #expect(abs(pts-Double(count)/20)<0.0001)
                if count==0 {
                    let expected=try #require(CGContext(data:nil,width:640,height:360,bitsPerComponent:8,bytesPerRow:2560,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
                    expected.draw(preview,in:CGRect(x:0,y:0,width:640,height:360))
                    CVPixelBufferLockBaseAddress(pixels,.readOnly)
                    defer {CVPixelBufferUnlockBaseAddress(pixels,.readOnly)}
                    let base=try #require(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to:UInt8.self)
                    let ref=try #require(expected.data).assumingMemoryBound(to:UInt8.self)
                    var sum=0
                    for y in 0..<360 {
                        for x in stride(from:0,to:2560,by:4) {
                            for c in 0..<3 {sum+=abs(Int(base[y*CVPixelBufferGetBytesPerRow(pixels)+x+c])-Int(ref[y*2560+x+c]))}
                        }
                    }
                    let mae=Double(sum)/(640*360*3)
                    print("FRAME MAE",mae)
                    #expect(mae<12)
                }
                count+=1
            }
            return count
        }.value
        print("EXPORTED",result)
        #expect(result==(ProcessInfo.processInfo.environment["NARU_FULL_EXPORT"]=="1" ? Int(ceil(drive.duration*20)) : 10))
    }
}
