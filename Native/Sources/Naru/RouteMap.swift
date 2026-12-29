import SwiftUI

/// View adjustments exist in screen space. Both the ink and hit testing use
/// this transform, including during a continuous pan or magnification.
struct TraceViewport:Equatable {
    var zoom=1.0
    var pan=CGSize.zero
    func transform(_ projection:GPSProjection,size:CGSize,follow:CGPoint?) -> CGAffineTransform {
        let base=projection.transform(size)
        let scale=base.a*zoom
        let center=follow ?? CGPoint(x:0.5,y:0.5)
        return CGAffineTransform(a:scale,b:0,c:0,d:scale,
            tx:size.width/2-center.x*scale+(follow == nil ? pan.width:0),
            ty:size.height/2-center.y*scale+(follow == nil ? pan.height:0))
    }
    func magnified(_ factor:Double,at offset:CGSize = .zero) -> Self {
        guard factor.isFinite,factor>0 else {return self}
        let next=min(512,max(1,zoom*factor)),ratio=next/zoom
        if next==1 {return Self()}
        return Self(zoom:next,pan:CGSize(width:(pan.width-offset.width)*ratio+offset.width,
                                          height:(pan.height-offset.height)*ratio+offset.height))
    }
}

/// Keep a single display path for the exact projection and interval.
/// Rebuilding it on every playhead tick is expensive on multi-hour routes.
private final class TraceHighlight {
    private var id:UUID?
    private var range:ClosedRange<Double>?
    private var path=Path()
    func resolve(_ projection:GPSProjection,_ selection:ClosedRange<Double>) -> Path {
        if id != projection.id || range != selection {
            path=projection.section(selection)
            id=projection.id;range=selection
        }
        return path
    }
}

private struct LocalTraceMap: View {
    let projection:GPSProjection
    let time:Double
    let analysis:ClosedRange<Double>
    let measured:Bool
    @Binding var viewport:TraceViewport
    @Binding var follow:Bool
    let pick:([Double])->Void
    @State private var dragOrigin:CGSize?
    @State private var zoomOrigin:TraceViewport?
    @State private var highlight=TraceHighlight()

    var body:some View {
        GeometryReader { geo in
            let size=geo.size
            let point=projection.point(at:time)
            let tx=viewport.transform(projection,size:size,follow:follow ? point:nil)
            let selected=highlight.resolve(projection,analysis)
            Canvas { context,size in
                let box=CGRect(origin:.zero,size:size)
                context.fill(Path(box),with:.color(Color(nsColor:.textBackgroundColor)))
                let unit=tx.a/projection.metresPerUnit
                // A metric grid keeps a local trajectory legible even when
                // the car is stopped. Never print a fictitious north arrow.
                let ideal=max(0.01,70/unit)
                let decade=pow(10,floor(log10(ideal)))
                let meters=([1.0,2,5,10].first{$0*decade>=ideal} ?? 10)*decade
                let step=meters*unit
                if step.isFinite && step>12 {
                    var grid=Path()
                    for x in stride(from:tx.tx.truncatingRemainder(dividingBy:step),through:size.width,by:step) {
                        grid.move(to:CGPoint(x:x,y:0));grid.addLine(to:CGPoint(x:x,y:size.height))
                    }
                    for y in stride(from:tx.ty.truncatingRemainder(dividingBy:step),through:size.height,by:step) {
                        grid.move(to:CGPoint(x:0,y:y));grid.addLine(to:CGPoint(x:size.width,y:y))
                    }
                    context.stroke(grid,with:.color(.secondary.opacity(0.16)),lineWidth:0.7)
                    let scale=meters>=1000 ? String(format:"%g km",meters/1000):String(format:"%g m",meters)
                    context.draw(Text(scale).font(.caption2.monospacedDigit()).foregroundStyle(.secondary),
                                 at:CGPoint(x:7,y:size.height-4),anchor:.bottomLeading)
                }
                func stroke(_ path:Path,_ color:Color,_ width:CGFloat,_ dash:[CGFloat]=[]) {
                    guard !path.isEmpty else {return}
                    context.stroke(path.applying(tx),with:.color(color),
                        style:.init(lineWidth:width,lineCap:.round,lineJoin:.round,dash:dash))
                }
                stroke(projection.route,.secondary.opacity(0.78),3)
                stroke(projection.otherRoute,.orange,2.5,[4,4])
                stroke(selected,.purple.opacity(0.82),5)
                let done=projection.progress(at:time)
                if done>0 {stroke(projection.route.trimmedPath(from:0,to:done),.teal,3)}
                func pin(_ p:CGPoint,_ color:Color,_ radius:CGFloat) {
                    let v=p.applying(tx)
                    let circle=Path(ellipseIn:CGRect(x:v.x-radius,y:v.y-radius,width:radius*2,height:radius*2))
                    context.fill(circle,with:.color(color));context.stroke(circle,with:.color(.white),lineWidth:1.5)
                }
                if let first=projection.primary.first {pin(first.point,.green,4.5)}
                if let last=projection.primary.last {pin(last.point,.red,4.5)}
                if let point {
                    if let heading=projection.heading(at:time) {
                        let p=point.applying(tx)
                        var arrow=Path()
                        arrow.move(to:CGPoint(x:0,y:-16))
                        arrow.addLine(to:CGPoint(x:6,y:-7));arrow.addLine(to:CGPoint(x:-6,y:-7));arrow.closeSubpath()
                        let icon=arrow.applying(CGAffineTransform(translationX:p.x,y:p.y).rotated(by:heading))
                        context.fill(icon,with:.color(.teal));context.stroke(icon,with:.color(.white),lineWidth:1)
                    }
                    pin(point,.teal,6)
                }
            }
            .clipped().contentShape(Rectangle())
            .accessibilityLabel(measured ? "GPS 주행 경로":"상대 주행 경로 추정")
            .accessibilityValue(point == nil ? "현재 위치 없음":RouteClock.timestamp(time,precise:true))
            .accessibilityIdentifier("trace.canvas").reviewControl("trace.canvas")
            .gesture(DragGesture(minimumDistance:0).onChanged {value in
                // Decide between a press and a pan by distance. A long
                // mouse-down or delayed UI frame must still be a click.
                guard dragOrigin != nil || hypot(value.translation.width,value.translation.height)>=3 else {return}
                if dragOrigin==nil {
                    dragOrigin = CGSize(width:tx.tx+tx.a/2-size.width/2,height:tx.ty+tx.d/2-size.height/2)
                    follow=false
                }
                let p=dragOrigin ?? .zero
                viewport.pan=CGSize(width:p.width+value.translation.width,height:p.height+value.translation.height)
            }.onEnded {value in
                defer {dragOrigin=nil}
                guard dragOrigin==nil,zoomOrigin==nil,
                      hypot(value.translation.width,value.translation.height)<3 else {return}
                pick(projection.candidates(at:value.location,transform:tx))
            })
            .simultaneousGesture(MagnifyGesture().onChanged {value in
                if zoomOrigin==nil {zoomOrigin=viewport}
                let offset=CGSize(width:(value.startAnchor.x-0.5)*size.width,height:(value.startAnchor.y-0.5)*size.height)
                viewport=(zoomOrigin ?? viewport).magnified(value.magnification,at:offset)
            }.onEnded {_ in zoomOrigin=nil})
        }
    }
}

enum PathMode:String,Codable,CaseIterable {
    case auto="자동",geographic="GPS 기록",relative="상대 경로"
}

struct RouteMap:View {
    let clock:RouteClock
    @Binding var mode:PathMode
    @State private var viewport=TraceViewport()
    @State private var follow=false
    @State private var fitToken=0
    @State private var apple=false
    @State private var consent=false
    @State private var appleError:String?
    @State private var candidates=[Double]()
    @State private var choosing=false
    private func fit(){
        follow=false;viewport=TraceViewport();fitToken &+= 1
    }
    private func pick(_ times:[Double]) {
        #if DEBUG
        if ProcessInfo.processInfo.environment["NARU_TRACE_REVIEW"] != nil {
            print("Route selected times",times.prefix(3))
        }
        #endif
        if times.count==1 {clock.seek(times[0])}
        else if times.count>1 {candidates=times;choosing=true}
    }
    var body: some View {
        let store=clock.trace
        Group {
            if let data=store.value, data.hasGPS || !data.legs.isEmpty {
                body(data)
            } else if store.busy || clock.drive?.readyTimes==false || clock.drive?.partial==true {
                ProgressView("주행 경로 확인 중").controlSize(.small)
            } else {
                VStack(spacing:6) {
                    Label("사용 가능한 경로 없음",systemImage:"location.slash").fontWeight(.medium)
                    Text(store.failure ?? store.value?.problem ?? "유효한 GPS 위치와 기기 이동 기록을 찾지 못했습니다.")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if store.failure != nil || store.value?.problem != nil {retry}
                }.padding(6)
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
        .onChange(of:clock.drive.map{ObjectIdentifier($0.plan)}) { _,_ in
            apple=false;consent=false;choosing=false;appleError=nil;fit()
        }
        .confirmationDialog("이 위치를 지난 시점",isPresented:$choosing,titleVisibility:.visible) {
            ForEach(Array(candidates.enumerated()),id:\.offset) { _,t in
                Button(RouteClock.timestamp(t,precise:true)){clock.seek(t)}
            }
            Button("취소",role:.cancel){}
        }
        .alert("Apple 지도 배경을 표시할까요?",isPresented:$consent) {
            Button("지도 표시") {mode = .geographic;appleError=nil;apple=true;fit()}
                .reviewControl("trace.allow")
            Button("취소",role:.cancel){}
        } message: {
            Text("이 주행의 지도 영역을 불러오기 위해 Apple 지도에 연결합니다. 원본 주행 파일을 보내지 않습니다. 경로만 보기는 오프라인으로 동작합니다.")
        }
    }

    private var retry: some View {
        Button("다시 읽기") {
            if let drive=clock.drive {clock.trace.request(drive,force:true)}
        }.controlSize(.small)
    }

    private func body(_ trace:RouteTrace) -> some View {
        let t=clock.time
        let leg=trace.leg(at:t)
        let isGPS=trace.hasGPS && (mode == .geographic || leg==nil ||
            (mode == .auto && trace.measured.point(at:t) != nil))
        let selected=isGPS ? trace.measured:leg ?? trace.measured
        let current=selected.point(at:t) != nil
        let onMap=isGPS && apple && selected.geographicRect != nil
        let problem=clock.trace.failure ?? trace.problem
        return GeometryReader {geo in
            let narrow=geo.size.width<345
            VStack(alignment:.leading,spacing:4) {
                HStack(spacing:5) {
                    Menu {
                        Picker("경로 표시",selection:$mode) {
                            Text("자동").tag(PathMode.auto)
                            Text("GPS 기록").tag(PathMode.geographic).disabled(!trace.hasGPS)
                            Text("상대 경로 추정").tag(PathMode.relative).disabled(leg==nil)
                        }
                        if let t=trace.measured.primary.first?.t {
                            Divider()
                            Button("첫 GPS 위치로 이동"){clock.seek(t);mode = .geographic;fit()}
                        }
                    } label:{
                        Text(isGPS ? "GPS 기록":"상대 경로 추정").fontWeight(.medium)
                    }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("경로 표시")
                    .onChange(of:mode) {_,value in if value != .geographic {apple=false};fit()}
                    if clock.trace.busy {
                        ProgressView().controlSize(.mini).help("경로 확인 중 · \(trace.read) / \(trace.total)")
                    }
                    if problem != nil || trace.incomplete>0 {
                        Menu {
                            Text(problem ?? "일부 로그가 불완전합니다.")
                            retry
                        } label:{Image(systemName:"exclamationmark.triangle.fill").foregroundStyle(.orange)}
                            .fixedSize().menuIndicator(.hidden).menuStyle(.borderlessButton)
                            .accessibilityLabel("경로 읽기 문제")
                    }
                    Spacer(minLength:0)
                    if trace.hasGPS, trace.measured.geographicRect != nil {
                        Button {
                            if onMap {apple=false;appleError=nil;fit()}
                            else {consent=true}
                        } label:{
                            if narrow {Image(systemName:onMap ? "map.fill":"map")}
                            else {Label(onMap ? "경로만":"Apple 지도",systemImage:onMap ? "map.fill":"map")}
                        }.help(onMap ? "지도 배경 끄기":"Apple 지도에서 GPS 기록 보기")
                            .accessibilityLabel(onMap ? "지도 배경 끄기":"Apple 지도에서 GPS 기록 보기")
                            .reviewControl("trace.apple")
                    }
                    if !onMap && !narrow {
                        Button {viewport=viewport.magnified(0.5)} label:{Image(systemName:"minus.magnifyingglass")}
                            .disabled(viewport.zoom<=1).help("축소").accessibilityLabel("축소")
                        Button {viewport=viewport.magnified(2)} label:{Image(systemName:"plus.magnifyingglass")}
                            .disabled(viewport.zoom>=512).help("확대").accessibilityLabel("확대").reviewControl("trace.zoom")
                    }
                    Button {follow.toggle()} label:{
                        Image(systemName:follow ? "location.fill":"location")
                            .foregroundStyle(follow ? Color.accentColor:Color.primary)
                    }.disabled(!current && !follow).help("현재 위치 추적")
                        .accessibilityLabel("현재 위치 추적").accessibilityValue(follow ? "켬":"끔")
                        .reviewControl("trace.follow")
                    Button {fit()} label:{Image(systemName:"arrow.up.left.and.arrow.down.right")}
                        .help("전체 경로 맞춤").accessibilityLabel("전체 경로 맞춤").reviewControl("trace.fit")
                }.controlSize(.small).buttonStyle(.borderless).font(.callout)
                if onMap {
                    AppleRouteMap(projection:selected,time:t,analysis:clock.analysis,follow:$follow,fitToken:fitToken,
                        onPick:pick,onFailure:{reason in appleError=reason;apple=false;fit()})
                        .reviewControl("trace.appleCanvas")
                } else {
                    LocalTraceMap(projection:selected,time:t,analysis:clock.analysis,measured:isGPS,
                                  viewport:$viewport,follow:$follow,pick:pick)
                        .onChange(of:isGPS){_,_ in fit()}
                        .onChange(of:selected.primary.first?.t){_,_ in
                            if !isGPS && !clock.trace.busy {fit()}
                        }
                }
                HStack(spacing:5) {
                    if let appleError {
                        Text(appleError).lineLimit(1).help(appleError)
                    } else if !current {
                        if isGPS,let target=trace.measured.nearestFix(to:t) {
                            Button("GPS 공백 · 가까운 기록으로 이동"){clock.seek(target)}.buttonStyle(.link)
                                .reviewControl("trace.fix")
                        } else if let target=selected.nearestFix(to:t) {
                            Button("이동 기록 공백 · 가까운 기록으로 이동"){clock.seek(target)}.buttonStyle(.link)
                        } else {Text("이 시점의 위치 없음")}
                    } else if !isGPS {
                        Text(mode == .auto ? "GPS 공백 · 상대 경로 · 오차 누적":"기기 이동 기준 · 오차 누적")
                            .lineLimit(1).help("로그에 기록된 속도와 자세로 구한 상대 경로입니다. 방위와 지리적 위치는 알 수 없으며 오차가 누적됩니다.")
                    } else {
                        Circle().fill(.teal).frame(width:7,height:7)
                        Text("현재 위치")
                        if !narrow {
                            Circle().fill(.purple).frame(width:7,height:7)
                            Text("분석 구간")
                            if !selected.comparison.isEmpty {Text("비교").foregroundStyle(.orange)}
                        }
                    }
                    Spacer(minLength:0)
                    Text(RouteClock.timestamp(t)).monospacedDigit().fixedSize()
                }.lineLimit(1).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
