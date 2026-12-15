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
    private var request:Double?
    private var running=false
    func seek(_ t:Double,source:String,drive:DriveData){
        request=t
        guard !running else{return}
        running=true
        Task {
            defer{running=false}
            while let target=request {
                request=nil
                do {
                    let image=try await Task.detached(priority:.userInitiated){
                        try drive.media.frame(source,at:target)
                    }.value
                    if let next=request,abs(next-target)>0.3 {frame=nil;status="탐색 중";continue}
                    frame=image;status=image==nil ? "영상 없음 · "+source : ""
                } catch {frame=nil;status=error.localizedDescription}
            }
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
                .id("\(ObjectIdentifier(drive))-\(source)")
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
                    .accessibilityElement().accessibilityLabel(source+" 카메라")
            }
            else {Text(pump.status).foregroundStyle(.white)}
        }.onChange(of:clock.time,initial:true){_,t in pump.seek(t,source:source,drive:drive)}
    }
}
