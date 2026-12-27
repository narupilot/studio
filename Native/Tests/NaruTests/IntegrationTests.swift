import Testing
import Foundation
import AVFoundation
@testable import Naru

@MainActor struct IntegrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NARU_ROUTE"] != nil))
    func originalRoute() async throws {
        let input=URL(fileURLWithPath:ProcessInfo.processInfo.environment["NARU_ROUTE"]!)
        let scratch=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:scratch)}
        let catalog=CatalogModel(live:true,storageURL:scratch)
        let ids=try await catalog.ingest(input,copy:false)
        let id=try #require(ids.first)
        try await catalog.verify(ids)
        let previewURL=try #require(catalog.videoURL(id))
        let thumbnail=try await CatalogImages.image(previewURL)
        #expect(thumbnail != nil && (thumbnail?.width ?? 0)<=480)
        let files=catalog.files(id)
        let plan=RoutePlan(files)
        let demand=StreamDemand(paths:["carState.vEgo","carState.aEgo","carState.steeringAngleDeg","modelV2.position.x.0"],packets:true,model:true)
        var prefix: DriveData?
        let drive=try await plan.snapshot(at:0,demand:demand) { prefix=$0 }
        #expect(prefix?.partial == true)
        #expect(prefix?.media.times.isEmpty == false)
        #expect(await plan.reads == 1)
        #expect(drive.sliceCount == 1)
        let duration=try await plan.extent() ?? drive.duration
        let measuredReads=await plan.reads
        let cameras=Set(files.filter {$0.segment==drive.focus}.compactMap{mediaSource($0.name)})
        #expect(!cameras.isEmpty)
        #expect(!drive.canPackets.isEmpty)
        print("REAL files",files.count,"duration",drive.duration,"signals",drive.paths.count,"frames",drive.media.times.count,"GPS",drive.gps.count,"events",drive.metadata["eventCount"] ?? "—")
        #expect(drive.paths.contains("carState.vEgo"))
        let speed=drive.points("carState.vEgo",in:0...drive.duration)
        #expect(!speed.isEmpty)
        let times=drive.media.times
        try #require(times.count>10)
        // Frozen independent pycapnp results, only for the official replay
        // sample. Other local drives never inherit its expected values.
        if ProcessInfo.processInfo.environment["NARU_PUBLIC_REPLAY"] == "1" {
            let first=try #require(drive.slices.first)
            let road=first.captures.filter{$0.camera==0}
            #expect(first.origin==429_534_365_231_386)
            #expect(first.info["eventCount"]=="82786")
            #expect(first.info["initWallTimeNS"]=="1772040629609080211")
            #expect(first.info["initMonoTimeNS"]=="429534385184802")
            #expect(road.count==1200)
            #expect(road.first?.sof==429_535_323_292_997 && road.first?.frameID==2)
            #expect(road.last?.sof==429_595_273_251_819 && road.last?.frameID==1201)
            #expect(speed.count==5865)
            #expect(abs(speed.reduce(0){$0+$1.value}/Double(speed.count)-18.11472116261276)<1e-8)
            #expect(speed.first.map{Int64(($0.t*1e9).rounded())+first.origin}==429_536_724_983_893)
            #expect(speed.last.map{Int64(($0.t*1e9).rounded())+first.origin}==429_595_368_454_647)
        }
        if ProcessInfo.processInfo.environment["NARU_PUBLIC_REPLAY"] == "1" {
            // Keep the exact same files on disk, omit only the log references.
            let videoFiles=files.filter { mediaSource($0.name) == "Road" }
            if let original = videoFiles.first {
                let raw = CatalogModel(live: true, storageURL: scratch.appendingPathComponent("standalone"))
                let rawIDs = try await raw.ingest(original.url, copy: false)
                let rawID = try #require(rawIDs.first)
                let session = Session(catalog: raw)
                session.open(rawIDs)
                await session.preparation?.value
                #expect(session.clock.panelError == nil)
                #expect(abs(raw.duration(rawID) - 60) < 0.001)
                #expect(raw.durationText(rawID) == "≈ 1:00")
                session.space = .library
            }
            let videoPlan=RoutePlan(videoFiles)
            let first=try await videoPlan.snapshot(at:0,demand:.playback)
            #expect(!first.hasLogs && !first.hasCaptureMapping)
            #expect(first.media.times.first==0)
            let end=try #require(try await videoPlan.extent())
            let n=videoFiles.count
            if n==16 || n<=3 {
                let expected=n==16 ? 924.1:Double(n)*60
                #expect(abs(end-expected)<0.001)
                let last=try await videoPlan.snapshot(at:expected-0.05,demand:.playback)
                #expect(last.exactEnd && abs(last.duration-end)<0.001)
                #expect(last.media.nearestStamp("Road",at:end-0.05)?.captureNS==nil)
                #expect(try await last.media.pixelBuffer("Road",at:end-0.05) != nil)
                print("STANDALONE",n,end)
            }
        }
        let middle=times[times.count/2]
        let active=try await plan.snapshot(at:middle,demand:.playback)
        #expect(active.media.nearestStamp("Road",at:middle)?.t == middle)
        #expect(await plan.reads == measuredReads)
        #expect(active.sliceCount==1)
        let interval=(middle-0.25)...(middle+0.25)
        let expected=drive.points("carState.vEgo",in:interval)
        #expect(active.points("carState.vEgo",in:interval)==expected)
        let reopened=try await RoutePlan(files).snapshot(at:middle,demand:.playback)
        #expect(reopened.points("carState.vEgo",in:interval)==expected)
        let series=try await RoutePlan(files).analyze(["carState.vEgo"],in:interval)
        #expect(series.points("carState.vEgo",in:interval)==expected)
        if duration>100 {
            let after=try await plan.snapshot(at:duration-5,demand:.playback)
            #expect(after.activeRange?.contains(duration-5)==true)
            #expect(after.sliceCount<=3 && after.focus != drive.focus)
            #expect(try await after.media.pixelBuffer("Road",at:duration-5) != nil)
        }
        let result=try await Task.detached{
            print("MODEL",drive.model(at:middle).count)
            try await withThrowingTaskGroup(of:Void.self) { group in
                for key in cameras {
                    group.addTask {
                        let stamp=try #require(drive.media.nearestStamp(key,at:middle))
                        print("TIMING",key,(stamp.t-middle)*1000)
                        #expect(abs(stamp.t-middle)<0.1)
                        let image=try await drive.media.frame(key,at:middle)
                        #expect(image != nil)
                    }
                }
                try await group.waitForAll()
            }
            for key in cameras {
                let frame=try await drive.media.frame(key,at:middle)
                print("DECODE",key,frame?.width ?? 0,frame?.height ?? 0)
                #expect(frame != nil)
            }
            print("HARDWARE",drive.media.hardwareAccelerated as Any,"mapping issues",drive.media.issues.count)
            let scene=StudioScene(items:[StudioItem(name:"Road",path:"Road",kind:"카메라",width:1920,height:1080),StudioItem(name:"Speed",path:"carState.vEgo")],drive:drive,duration:duration)
            let signal=speed.map{AnalysisPoint(t:$0.t,value:$0.value)}
            let stats=try #require(AnalysisEngine.statistics(signal))
            #expect(stats.count==signal.count)
            #expect(abs(stats.mean-signal.reduce(0.0){$0+$1.value}/Double(signal.count))<0.00001)
            #expect(!AnalysisEngine.spectrum(signal).isEmpty)
            let full=ProcessInfo.processInfo.environment["NARU_FULL_EXPORT"]=="1"
            let interval=full ? 0...duration : middle...(middle+0.5)
            let size=CGSize(width:640,height:360)
            var references=[0:try await scene.image(at:interval.lowerBound,size:size)]
            if full {
                // Independently open the original at interior frames on both sides
                // of segment boundaries. Comparing only t=0 can compare two slates.
                let verifier=RoutePlan(files)
                let request=StreamDemand(paths:StudioScene.channels(scene.items),browse:false,positions:false)
                var checkpoints = Set([600,1199,1200,1225,2399,2400,2425])
                if ProcessInfo.processInfo.environment["NARU_PUBLIC_REPLAY"] == "1" {
                    // In this recording the first road frame arrives ~0.958 s
                    // after time zero. Check both sides of every real file cut.
                    let segments = files.filter { mediaSource($0.name) == "Road" }.count
                    for n in 1..<max(1, segments) {
                        let cut = 1200 * n
                        checkpoints.formUnion([cut + 18, cut + 20])
                    }
                    if segments == 16 { checkpoints.insert(18490) }
                }
                for offset in checkpoints.sorted() where Double(offset)/20 < duration {
                    let t=Double(offset)/20
                    let source=try await verifier.snapshot(at:t,demand:request,neighbors:true)
                    if ProcessInfo.processInfo.environment["NARU_PUBLIC_REPLAY"] == "1" {
                        #expect(source.media.nearestStamp("Road",at:t) != nil)
                    }
                    references[offset]=try await StudioScene(items:scene.items,drive:source,duration:duration).image(at:t,size:size)
                }
            }
            #expect(references[0]?.width==640)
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
                if let preview=references.removeValue(forKey:count) {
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
                    print("FRAME MAE",count,mae)
                    #expect(mae<12)
                }
                count+=1
            }
            #expect(reader.status == .completed)
            #expect(references.isEmpty)
            let file=SourceFile(url:output,segment:0,name:output.lastPathComponent)
            let reopened=try DriveMedia(files:[file],frames:[])
            #expect(reopened.times.count == count)
            let timingOK=reopened.times.enumerated().allSatisfy { abs($0.element-Double($0.offset)/20)<0.0001 }
            #expect(timingOK)
            for i in [0,count-1,count/2] where i >= 0 {
                #expect(try await reopened.pixelBuffer("Road",at:Double(i)/20) != nil)
            }
            #expect(reopened.issues.isEmpty)
            print("REOPENED",reopened.times.count,"timestamps, sampled first, last and middle")
            return count
        }.value
        print("EXPORTED",result)
        #expect(result==(ProcessInfo.processInfo.environment["NARU_FULL_EXPORT"]=="1" ? Int(ceil(duration*20)) : 10))
    }
}
