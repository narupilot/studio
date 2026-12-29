import SwiftUI

struct RealTrack:View {
    let drive:DriveData
    let track:RouteTrack
    let axis:TimeAxis
    let color:Color
    var body:some View {
        let curve=track == .speed || track == .motion
        let data=curve ? drive.series(track == .speed ? "carState.vEgo":"carState.aEgo",in:axis.range,pixels:Int(max(1,axis.width))) : []
        Canvas {ctx,size in
            if curve {
                guard let low=data.map(\.value).min(),let high=data.map(\.value).max() else{return}
                var line=Path(),prev = -Double.infinity
                for p in data {
                    let y=(p.value-low)/max(0.001,high-low)
                    let point=CGPoint(x:axis.x(p.t),y:3+(1-y)*(size.height-6))
                    if p.startsRun || !prev.isFinite{line.move(to:point)}
                    else {line.addLine(to:point)}
                    prev=p.t
                }
                ctx.stroke(line,with:.color(color),lineWidth:1.4)
            } else if track == .video {
                let streams=(drive.overviewCoverage ?? drive.media.coverage).sorted{$0.key<$1.key}
                let h=size.height/CGFloat(max(1,streams.count))
                for (i,source) in streams.enumerated(){
                    for r in source.value where r.overlaps(axis.range){
                        let x=max(0,axis.x(r.lowerBound))
                        let width=min(size.width,axis.x(r.upperBound))-x
                        let rect=CGRect(x:x,y:h*Double(i)+1,width:max(1,width),height:max(1,h-2))
                        ctx.fill(Path(rect),with:.color(color.opacity(0.65)))
                    }
                }
            } else {
                for p in drive.gps where axis.range.contains(p.t) {
                    ctx.fill(Path(CGRect(x:axis.x(p.t),y:6,width:1,height:size.height-12)),with:.color(color))
                }
            }
        }.accessibilityLabel(track.title)
    }
}

import AVFoundation

// A display layer consumes the decoder's IOSurface directly. No per-frame CGImage,
// SwiftUI Image or view identity change is involved in Workbench playback.
private struct Presentation: @unchecked Sendable {
    let buffer: CMSampleBuffer
    let size: CGSize
    let note: String?
    #if DEBUG
    let annotated: Bool
    #endif

    static func decode(_ stamp:FrameStamp, media:DriveMedia, drive:DriveData,
                       overlay: CameraOverlay?, mount:MountAdjustment, blender:CameraInkBlender,
                       at time:Double, timed:Bool) async throws -> Presentation? {
        // Keeping video and graphics in a single sample makes AVFoundation's
        // scheduled presentation atomic at every playback rate and seek.
        return try await MediaWorkers.playback.run {
            guard let original=try media.bufferForRendering(stamp.source,at:stamp.t) else {return nil}
            try Task.checkCancellation()
            guard let overlay else {return try Presentation(original,at:time,timed:timed)}
            do {
                let ink=try CameraInk.render(overlay,drive:drive,stamp:stamp,
                                             width:CVPixelBufferGetWidth(original),height:CVPixelBufferGetHeight(original),
                                             mount:mount)
                guard let graphic=ink.image else {
                    return try Presentation(original,at:time,timed:timed,note:ink.note)
                }
                let composite=try blender.composite(original,overlay:graphic)
                return try Presentation(composite,at:time,timed:timed,annotated:true)
            } catch is CancellationError {throw CancellationError()}
            catch {
                return try Presentation(original,at:time,timed:timed,note:error.localizedDescription)
            }
        }
    }

    init(_ pixel: CVPixelBuffer, at time: Double, timed:Bool, note:String?=nil, annotated:Bool=false) throws {
        self.note=note
        #if DEBUG
        self.annotated=annotated
        #endif
        var format: CMVideoFormatDescription?
        var status=CMVideoFormatDescriptionCreateForImageBuffer(allocator:kCFAllocatorDefault,
            imageBuffer:pixel,formatDescriptionOut:&format)
        guard status==noErr, let format else {throw MediaError.decode(status)}
        var sample:CMSampleBuffer?
        var timing=CMSampleTimingInfo(duration:.invalid,presentationTimeStamp:CMTime(seconds:time,
            preferredTimescale:1_000_000_000),decodeTimeStamp:.invalid)
        status=CMSampleBufferCreateReadyWithImageBuffer(allocator:kCFAllocatorDefault,imageBuffer:pixel,
            formatDescription:format,sampleTiming:&timing,sampleBufferOut:&sample)
        guard status==noErr, let sample else {throw MediaError.decode(status)}
        if !timed { sample.sampleAttachments[0][.displayImmediately]=true }
        buffer=sample
        size=CGSize(width:CVPixelBufferGetWidth(pixel),height:CVPixelBufferGetHeight(pixel))
    }
}

@MainActor @Observable private final class CameraState {
    var message="영상 준비 중"
    var overlayNote: String?
    func show(_ text:String) { if message != text {message=text} }
}

@MainActor private final class CameraSurface:NSView {
    private let video=AVSampleBufferDisplayLayer()
    private let blender=CameraInkBlender()
    private var overlay: CameraOverlay?
    private var mount=MountAdjustment.zero
    private let subscription=UUID()
    private let source:String
    private weak var clock:RouteClock?
    private let state:CameraState
    private var sizeBinding:Binding<CGSize>
    private var drive:DriveData?
    private var displayed:FrameStamp?
    // The renderer can retain a still while we repaint that exposure.
    // displayed tracks queue state. visibleStamp survives a graphics flush.
    private var visibleStamp:FrameStamp?
    private var requested:FrameStamp?
    private var worker:Task<Presentation?,Error>?
    private var generation=0
    private var queued=false
    private var ready=[FrameStamp:Presentation]()
    // Only these predicted frames have been handed to AVFoundation. Every
    // discontinuity invalidates them together with the pending decode work.
    private var scheduled=Set<FrameStamp>()
    private var epoch:UInt64=0
    private var prediction:Task<Void,Never>?
    private var predicting:FrameStamp?
    private var feedback:Task<Void,Never>?
    #if DEBUG
    @objc private func displayReady() {
        if video.isReadyForDisplay {LoadMetrics.frame()}
    }
    #endif

    init(source:String,clock:RouteClock,state:CameraState,size:Binding<CGSize>) {
        self.source=source; self.clock=clock; self.state=state; sizeBinding=size
        super.init(frame:.zero)
        #if DEBUG
        LoadMetrics.signpost("surface")
        LoadMetrics.register(video.sampleBufferRenderer,key:source)
        #endif
        wantsLayer=true
        epoch=clock.discontinuity
        video.controlTimebase=clock.mediaTimebase
        video.videoGravity = .resizeAspect
        video.backgroundColor=CGColor(gray:0,alpha:1)
        layer?.addSublayer(video)
        setAccessibilityElement(true)
        setAccessibilityLabel(source+" 카메라")
        setAccessibilityRole(.image)
        clock.subscribeToMedia(subscription){ [weak self] t in self?.update(t) }
        #if DEBUG
        if CommandLine.arguments.contains("--measure-open") {
            NotificationCenter.default.addObserver(self,selector:#selector(displayReady),
                name:.AVSampleBufferDisplayLayerReadyForDisplayDidChange,object:video)
        }
        #endif
    }
    required init?(coder:NSCoder) {nil}

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.frame=bounds
        CATransaction.commit()
    }

    func bind(_ data:DriveData, overlay:CameraOverlay?, mount:MountAdjustment) {
        let changed=self.overlay != overlay || (overlay != nil && self.mount != mount)
        self.overlay=overlay;self.mount=mount
        guard drive == nil || changed else {return}
        if changed {invalidateInk()}
        drive=data
        Task { @MainActor [weak self] in
            guard let self,let clock=self.clock else{return}
            self.update(clock.time)
        }
    }

    private func invalidateInk() {
        supersede()
        clearPrediction()
        // The same exposure can now have different geometry. Discard any
        // scheduled samples but leave the last complete image until replaced.
        video.sampleBufferRenderer.flush()
        displayed=nil
    }

    func stop() {
        clock?.unsubscribe(subscription)
        clock=nil; drive=nil
        cancel()
        clearPrediction()
        video.sampleBufferRenderer.flush()
    }
    private func cancel() {
        generation &+= 1
        worker?.cancel(); worker=nil
        feedback?.cancel(); feedback=nil
        requested=nil; queued=false
    }
    private func supersede() {
        // Cancellation can take a decoder call to finish. Keep the handle and
        // coalesce all subsequent input until its completion releases the slot.
        worker?.cancel()
        feedback?.cancel()
        feedback = nil
        queued = false
    }
    private func clear(_ message:String) {
        if worker != nil {supersede()}
        if !ready.isEmpty || prediction != nil {clearPrediction()}
        if visibleStamp != nil {
            video.sampleBufferRenderer.flush(removingDisplayedImage:true,completionHandler:nil)
            visibleStamp=nil
            displayed=nil
        }
        state.show(message)
        state.overlayNote=nil
    }
    private func update(_ time:Double) {
        guard let clock, let drive = clock.drive, self.drive?.plan === drive.plan else { return }
        if overlay != nil,let old=self.drive, old !== drive,
           !drive.preservesProjection(of:old,at:time,source:source) {invalidateInk()}
        self.drive = drive
        var media = drive.media
        // During cross-file scrubbing the visible graph may already have
        // encountered the precise capture mapping. Never use that shortcut
        // over an explicit gap, a failed window, or fallback timestamps.
        if !clock.playing, drive.hasLogs, drive.readyTimes, !drive.partial,
           clock.panelError == nil, drive.gap?.contains(time) != true,
           !drive.slices.contains(where: { $0.start <= time && time <= $0.end }),
           let visited = drive.plan.cameraWindows.lookup(time),
           visited.nearestStamp(source, at: time)?.captureNS != nil {
            media = visited
        }
        if epoch != clock.discontinuity {
            epoch = clock.discontinuity
            supersede()
            let hadQueue = !scheduled.isEmpty
            let samePausedPixel = !clock.playing && !hadQueue && displayed != nil
                && media.nearestStamp(source, at: time) == displayed
            clearPrediction()
            // A paused scrub within the same camera frame changes the clock,
            // not the pixel. Flush exactly once when the timestamp can regress.
            if !samePausedPixel {
                if !hadQueue { video.sampleBufferRenderer.flush() }
                displayed = nil
            }
        }
        guard drive.readyTimes else {return}
        guard let stamp=media.nearestStamp(source,at:time) else {
            if drive.partial || (drive.hasLogs && drive.gap?.contains(time) != true && !drive.slices.contains(where:{$0.start<=time && $0.end>=time})) {
                clear(clock.panelError ?? "영상 준비 중")
            } else { clear(source+" · 이 시점의 영상 없음") }
            return
        }
        if stamp==displayed {
            if worker != nil {supersede()}
            state.show("")
            if clock.playing {
                if ready.count>scheduled.count {submitReady()}
                predict(after:stamp,in:drive)
            }
            return
        }
        if let frame=ready.removeValue(forKey:stamp) {
            if worker != nil {supersede()}
            show(frame,stamp:stamp,drive:drive)
            return
        }
        if let displayed, stamp.t < displayed.t || (!stamp.usesMovieTime && stamp.t-displayed.t > 0.35) { clearPrediction() }
        if stamp==requested {queued=worker?.isCancelled==true;return}
        if let requested,worker?.isCancelled == false,clock.playing,stamp.t>=requested.t,stamp.t-requested.t<0.25 {
            queued=true; return
        }
        // At most one interactive decode runs per surface, even during a
        // high-frequency scrub. The next work item reads the current playhead.
        if worker != nil {
            supersede()
            queued=true
            return
        }
        cancel()
        let token=generation
        requested=stamp
        if let visibleStamp, visibleStamp != stamp, !clock.playing {
            feedback=Task { [weak self] in
                do {try await Task.sleep(for:.milliseconds(90))} catch {return}
                guard !Task.isCancelled,let self,self.generation==token,self.requested==stamp,
                      self.worker?.isCancelled==false else{return}
                self.state.show("탐색 중")
            }
        }
        let key=source, decoder=media, overlay=overlay, mount=mount, blender=blender
        // A frozen media clock needs a sample at the exact seek time, even
        // for a held frame. DisplayImmediately conflicts with controlTimebase.
        let timed = clock.mediaTimebase != nil
        let presentationTime = clock.playing ? min(time,stamp.t):time
        let requestEpoch = clock.discontinuity
        let work=Task.detached(priority:.userInitiated) { () throws -> Presentation? in
            try await Presentation.decode(stamp,media:decoder,drive:drive,overlay:overlay,
                                          mount:mount,blender:blender,at:presentationTime,timed:timed)
        }
        worker=work
        Task { [weak self] in
            let result=await work.result
            guard let self,self.generation==token,let clock=self.clock,clock.drive?.plan === drive.plan else{return}
            self.worker=nil; self.requested=nil; self.feedback?.cancel(); self.feedback=nil
            if !work.isCancelled && requestEpoch == clock.discontinuity {
                switch result {
                case .success(.some(let frame)):self.show(frame,stamp:stamp,drive:drive)
                case .success(.none):self.clear(key+" · 프레임 없음")
                case .failure(let error):self.clear(error.localizedDescription)
                }
            }
            // Even a seek back to the same stamp may have cancelled its
            // in-flight decode. Re-read the latest demand after a clock jump.
            if self.queued || requestEpoch != clock.discontinuity {
                self.queued=false
                self.update(clock.time)
            }
        }
    }

    private func show(_ frame:Presentation,stamp:FrameStamp,drive:DriveData) {
        guard let clock else{return}
        let renderer=video.sampleBufferRenderer
        if renderer.requiresFlushToResumeDecoding || renderer.status == .failed {
            renderer.flush()
            scheduled.removeAll()
        }
        let wasScheduled=scheduled.contains(stamp)
        scheduled=scheduled.filter {$0.t > stamp.t}
        if !wasScheduled {
            renderer.enqueue(frame.buffer)
            #if DEBUG
            LoadMetrics.verifyRequest(source,stamp:stamp,buffer:frame.buffer,annotated:frame.annotated,note:frame.note)
            LoadMetrics.submit(source,stamp:stamp,now:clock.time)
            #endif
        }
        displayed=stamp
        if state.overlayNote != frame.note {state.overlayNote=frame.note}
        visibleStamp=stamp
        if sizeBinding.wrappedValue != frame.size {sizeBinding.wrappedValue=frame.size}
        state.show("")
        #if DEBUG
        LoadMetrics.delivered(source,stamp:stamp,now:clock.time)
        #endif
        if clock.playing {predict(after:stamp,in:drive)}
    }

    private func clearPrediction() {
        prediction?.cancel(); prediction=nil; predicting=nil
        ready.removeAll(keepingCapacity:true)
        if !scheduled.isEmpty {
            video.sampleBufferRenderer.flush()
            scheduled.removeAll(keepingCapacity:true)
        }
    }
    private func predict(after stamp:FrameStamp,in data:DriveData) {
        guard prediction==nil,predicting != stamp else{return}
        let next=data.media.successors(of:stamp,limit:4)
        ready=ready.filter {next.contains($0.key)}
        let missing=next.enumerated().compactMap { index, frame -> (FrameStamp,Double)? in
            guard ready[frame]==nil else{return nil}
            // Match inspection and export. A container PTS is the start
            // of a picture, while camera captures use the nearest sample.
            let previous=index>0 ? next[index-1].t:stamp.t
            return (frame,frame.displayTime(after: previous))
        }
        predicting=stamp
        guard !missing.isEmpty else{return}
        let media=data.media, timed=clock?.mediaTimebase != nil
        let overlay=overlay, mount=mount, blender=blender
        prediction=Task.detached(priority:.userInitiated) { [weak self] in
            for (frame,deadline) in missing {
                guard !Task.isCancelled else{return}
                do {
                    guard let sample=try await Presentation.decode(frame,media:media,drive:data,overlay:overlay,
                                                                  mount:mount,blender:blender,at:deadline,timed:timed) else {break}
                    guard !Task.isCancelled else{return}
                    await self?.store(sample,for:frame,from:stamp)
                } catch {break}
            }
            await self?.finishPrediction(stamp)
        }
    }
    private func store(_ image:Presentation,for stamp:FrameStamp,from start:FrameStamp) {
        guard !Task.isCancelled,predicting==start,let current=displayed,
              stamp.t>current.t,(stamp.usesMovieTime || stamp.t-current.t<0.5),ready.count<4 else{return}
        ready[stamp]=image
        submitReady()
    }
    private func submitReady() {
        // A renderer can briefly apply backpressure after a seek or a flush.
        // Retry the ordered prefix on subsequent ticks. Never strand an earlier
        // ready frame or submit later frames in front of it.
        let renderer=video.sampleBufferRenderer
        guard let clock,clock.playing,clock.mediaTimebase != nil,clock.discontinuity==epoch,
              !renderer.requiresFlushToResumeDecoding else{return}
        for stamp in ready.keys.sorted(by:{$0.t<$1.t}) where !scheduled.contains(stamp) {
            guard renderer.isReadyForMoreMediaData,let frame=ready[stamp] else{break}
            renderer.enqueue(frame.buffer)
            scheduled.insert(stamp)
            #if DEBUG
            LoadMetrics.verifyRequest(source,stamp:stamp,buffer:frame.buffer,annotated:frame.annotated,note:frame.note)
            LoadMetrics.submit(source,stamp:stamp,now:clock.time)
            #endif
        }
    }
    private func finishPrediction(_ start:FrameStamp) {
        guard !Task.isCancelled,predicting==start else{return}
        prediction=nil
        if let now=displayed,now != start,let drive,clock?.playing==true {predict(after:now,in:drive)}
    }
}

private struct DirectVideo:NSViewRepresentable {
    let clock:RouteClock
    let drive:DriveData
    let source:String
    let state:CameraState
    let overlay:CameraOverlay?
    let mount:MountAdjustment
    @Binding var nativeSize:CGSize
    func makeNSView(context:Context)->CameraSurface {
        CameraSurface(source:source,clock:clock,state:state,size:$nativeSize)
    }
    func updateNSView(_ view:CameraSurface,context:Context) {view.bind(drive,overlay:overlay,mount:mount)}
    static func dismantleNSView(_ view:CameraSurface,coordinator:()) {view.stop()}
}

struct PlaybackCamera:View {
    let clock:RouteClock
    let source:String
    let overlay:CameraOverlay?
    @Binding var nativeSize:CGSize
    var body:some View {
        if let drive=clock.drive {
            LiveCamera(clock:clock,source:source,drive:drive,overlay:overlay,nativeSize:$nativeSize)
                .id("\(ObjectIdentifier(drive.plan))-\(source)")
        } else {
            #if DEBUG
            SyntheticCamera(clock:clock,source:source)
            #else
            Text("열린 주행 없음")
            #endif
        }
    }
}

private struct LiveCamera:View {
    let clock:RouteClock
    let source:String
    let drive:DriveData
    let overlay:CameraOverlay?
    @Binding var nativeSize:CGSize
    @State private var state=CameraState()
    var body:some View {
        DirectVideo(clock:clock,drive:drive,source:source,state:state,overlay:overlay,mount:clock.mount.adjustment,nativeSize:$nativeSize)
            .background(.black)
            .overlay(alignment:.bottomLeading) {
                if overlay != nil, state.message.isEmpty, let note=state.overlayNote {
                    Label(note,systemImage:"viewfinder").font(.caption)
                        .foregroundStyle(.white).padding(6).background(.black.opacity(0.8))
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if !state.message.isEmpty {
                    Text(clock.panelError ?? state.message).font(.callout)
                        .foregroundStyle(.white).padding(6).background(.black.opacity(0.8))
                }
            }
    }
}
