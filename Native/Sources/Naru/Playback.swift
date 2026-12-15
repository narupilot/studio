import SwiftUI

struct RealTrack:View {
    let drive:DriveData
    let track:RouteTrack
    let axis:TimeAxis
    let color:Color
    var body:some View {
        let _=drive.revision
        let curve=track == .speed || track == .motion
        let data=curve ? drive.series(track == .speed ? "carState.vEgo":"carState.aEgo",in:axis.range,pixels:Int(max(1,axis.width))) : []
        Canvas {ctx,size in
            if curve {
                guard let low=data.map(\.value).min(),let high=data.map(\.value).max() else{return}
                var line=Path(),prev = -Double.infinity
                for p in data {
                    let y=(p.value-low)/max(0.001,high-low)
                    let point=CGPoint(x:axis.x(p.t),y:3+(1-y)*(size.height-6))
                    if p.t-prev>max(0.5,(axis.range.upperBound-axis.range.lowerBound)/max(axis.width,1)*2){line.move(to:point)}
                    else {line.addLine(to:point)}
                    prev=p.t
                }
                ctx.stroke(line,with:.color(color),lineWidth:1.4)
            } else if track == .video {
                let streams=drive.media.coverage.sorted{$0.key<$1.key}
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
@MainActor @Observable final class CameraPump {
    var frame:CGImage?
    var status="영상 준비 중"
    private var worker:Task<CGImage?,Error>?
    private var queued:(Double,DriveData)?
    private var generation=0
    private var pendingTime=0.0
    func stop(){
        generation &+= 1
        worker?.cancel();worker=nil;queued=nil
    }
    func seek(_ t:Double,source:String,drive:DriveData,playing:Bool){
        if playing, worker != nil,abs(t-pendingTime)<0.3,drive.readyTimes {
            queued=(t,drive);return
        }
        stop()
        let token=generation
        let preview = !drive.readyTimes
        if !playing && (t != pendingTime || preview) {frame=nil}
        pendingTime=t
        status="영상 준비 중"
        if preview && t != 0 {return}
        let work=Task.detached(priority:.userInitiated){ () throws ->CGImage? in
            if preview {
                guard let first=drive.plan.files.first(where:{mediaSource($0.name)==mediaSource(source)}) else{return nil}
                return try DriveMedia.poster(first)
            }
            return try drive.media.frame(source,at:t)
        }
        worker=work
        Task {
            let result=await work.result
            guard generation==token else{return}
            worker=nil
            switch result {
            case .success(let image):
                frame=image
                status=image==nil ? "영상 없음 · "+source : preview ? "첫 프레임 · 동기화 대기" : drive.hasLogs && drive.metadata["captureFallback"]==nil && drive.media.verified(source,at:t) ? "" : "미동기화"
            case .failure(let error):frame=nil;status=error.localizedDescription
            }
            if let (time,data)=queued {seek(time,source:source,drive:data,playing:true)}
        }
    }
}
struct PlaybackCamera:View {
    let clock:RouteClock
    let source:String
    @Binding var nativeSize:CGSize
    var body:some View {
        if let drive=clock.drive {
            LiveCamera(clock:clock,source:source,drive:drive,nativeSize:$nativeSize)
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
    @Binding var nativeSize:CGSize
    @State private var pump=CameraPump()
    var body:some View {
        ZStack {
            Color.black
            if let frame=pump.frame {
                Image(decorative:frame,scale:1).resizable().scaledToFit()
                    .onChange(of:CGSize(width:frame.width,height:frame.height),initial:true){_,size in nativeSize=size}
                    #if DEBUG
                    .onAppear {LoadMetrics.frame()}
                    #endif
                    .accessibilityElement().accessibilityLabel(source+" 카메라")
            }
            if !pump.status.isEmpty {
                Text(!drive.readyTimes ? clock.panelError ?? pump.status : pump.status)
                    .foregroundStyle(.white).padding(4).background(.black.opacity(0.75))
                    .frame(maxHeight:.infinity,alignment:pump.frame == nil ? .center:.bottom)
            }
        }.onChange(of:clock.time,initial:true){_,t in pump.seek(t,source:source,drive:drive,playing:clock.playing)}
        .onChange(of:ObjectIdentifier(drive.media)){_,_ in
            pump.seek(clock.time,source:source,drive:drive,playing:clock.playing)
        }.onDisappear {pump.stop()}
    }
}
