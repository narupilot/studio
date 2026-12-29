import SwiftUI
import AppKit

struct InferenceControls: View {
    @Binding var settings: InferenceSettings
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            ForEach(InferenceLayer.allCases,id:\.self) { layer in
                if layer == .primary || layer == .predictions { Divider() }
                Toggle(isOn:Binding(get:{settings.layers.contains(layer)},set:{ enabled in
                    if enabled {settings.layers.insert(layer)} else {settings.layers.remove(layer)}
                })) {
                    HStack(spacing:6) {
                        Text(layer.title)
                        Spacer(minLength:2)
                        switch layer {
                        case .primary: Text("P").accessibilityHidden(true)
                        case .secondary: Text("2").accessibilityHidden(true)
                        case .traffic: Text("R?").accessibilityHidden(true)
                        case .modelLeads: Text("M?").accessibilityHidden(true)
                        case .relativeAcceleration: Text("Δa  m/s²").accessibilityHidden(true)
                        case .movement: Image(systemName:"location.north.fill").accessibilityHidden(true)
                        case .tracks: Text("○").accessibilityHidden(true)
                        case .predictions: Text("M1…").accessibilityHidden(true)
                        default: EmptyView()
                        }
                    }.contentShape(Rectangle())
                }.toggleStyle(.checkbox).accessibilityIdentifier("inference."+layer.rawValue).reviewControl("inference."+layer.rawValue)
            }
            Divider()
            Button("차량은 모델 기록만 보기") {settings.layers.showModelVehicles()}
                .buttonStyle(.link).controlSize(.small).reviewControl("inference.modelOnly")
            Toggle("제어 해제 중에도 차선과 경로 표시",isOn:$settings.showWhileInactive)
                .toggleStyle(.checkbox).controlSize(.small)
            HStack {
                Button("모두 켜기"){settings.layers=Set(InferenceLayer.allCases)}
                Button("모두 끄기"){settings.layers=[]}
                Spacer(minLength:2)
                Button("기본값"){settings.layers=InferenceSettings().layers;settings.showWhileInactive=false}
            }.buttonStyle(.link).controlSize(.small)
        }
    }
}

struct InferenceInspector: View {
    @Binding var settings: InferenceSettings
    let clock:RouteClock
    var body: some View {
        Picker("배경",selection:$settings.source) {
            ForEach(RoadSource.allCases,id:\.self){ Text($0.title).tag($0) }
        }
        if settings.source != .diagram {
            MountButton(clock:clock,source:settings.source == .wide ? "Wide":"Road")
        }
        InferenceControls(settings:$settings)
        Text("P와 2는 기록된 선행차, R?는 레이더 이동체입니다. M?는 모델이 기록한 선행차 후보입니다. 같은 위치의 후보는 한 번만 표시합니다. M 번호는 예측 순서이며 차를 식별하지 않습니다. x는 기기에서 잰 전방 거리, Δa는 자차 대비 가속도입니다.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        if settings.source != .diagram {
            Text("전방 노면을 평면으로 펼칩니다. 카메라 밖은 비어 있고, 차량 등 높이가 있는 물체와 광각 가장자리는 늘어질 수 있습니다.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }
}

struct PredictionPanel: View {
    let clock: RouteClock
    @Binding var settings: InferenceSettings
    @State private var options=false
    @State private var status=RoadStatus()
    @State private var details=false

    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:6) {
                Picker("배경",selection:$settings.source) {
                    ForEach(RoadSource.allCases,id:\.self){ Text($0.title).tag($0) }
                }.labelsHidden().fixedSize().help("노면에 투영할 영상 선택 · 두 카메라는 협각 중앙과 광각 주변부를 결합합니다.")
                Picker("전방 거리",selection:$settings.distance) {
                    ForEach(InferenceSettings.ranges,id:\.self) { Text("\($0) m").tag($0) }
                }.labelsHidden().fixedSize()
                Spacer(minLength:0)
                if settings.source != .diagram {
                    MountButton(clock:clock,source:settings.source == .wide ? "Wide":"Road",compact:true)
                }
                Button {options.toggle()} label: {
                    Label("표시 항목",systemImage:"checklist")
                }.fixedSize().popover(isPresented:$options,arrowEdge:.bottom) {
                    InferenceControls(settings:$settings).frame(width:240).padding()
                }.help("경로, 차선, 선행차와 보조 정보 표시").accessibilityIdentifier("inference.layers").reviewControl("inference.layers")
            }.controlSize(.small).padding(.horizontal,8).frame(height:30)
            if let drive=clock.drive {
                RoadHost(clock:clock,settings:settings,mount:clock.mount.adjustment,playing:clock.playing,identity:ObjectIdentifier(drive),status:status)
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                    .background(.black).clipped()
                    .overlay {
                        if let error=status.error {
                            Text(error).font(.caption).foregroundStyle(.white).padding()
                        } else if status.source==nil { ProgressView().controlSize(.small).colorScheme(.dark) }
                    }
                HStack(spacing:6) {
                    if let source=status.source {
                        Image(systemName:source == .diagram ? "square.grid.3x3" : "video")
                        Text(source == .blend ? "협각 + 광각":source.title).fontWeight(.medium).fixedSize()
                    }
                    if let note=status.note {
                        Text(note).lineLimit(1).help(note)
                    } else if let observation=status.observation {
                        Spacer(minLength:0)
                        Text(observation).lineLimit(1).help(observation)
                    } else {
                        Spacer(minLength:0)
                        ViewThatFits(in:.horizontal) {
                            HStack(spacing:8) {
                                if settings.layers.contains(.primary) {Text("P 주 선행차")}
                                if settings.layers.contains(.secondary) {Text("2 다른 선행차")}
                                if settings.layers.contains(.traffic) {Text("R? 이동체 추정")}
                                if settings.layers.contains(.tracks) {Text("○ 반사점")}
                            }.fixedSize()
                            Text("전방 노면").fixedSize()
                        }
                    }
                    Spacer(minLength:0)
                    if !settings.layers.isDisjoint(with:[.modelLeads,.predictions]) {
                        Button {details.toggle()} label: {Image(systemName:"info.circle")}
                            .buttonStyle(.borderless).help("기록된 모델 예측과 확률")
                            .accessibilityLabel("기록된 모델 예측과 확률").reviewControl("inference.records")
                            .popover(isPresented:$details) {LeadRecordView(leads:status.observations)}
                    }
                }.frame(height:21).padding(.horizontal,8).font(.caption).foregroundStyle(.secondary)
            } else {
                ContentUnavailableView("주행 기록 없음",systemImage:"road.lanes")
            }
        }
    }
}

@MainActor @Observable private final class RoadStatus {
    var note:String?
    var source:RoadSource?
    var error:String?
    var observation:String?
    var observations:[LeadPrediction]?
}

private struct RoadHost: NSViewRepresentable {
    let clock: RouteClock
    let settings: InferenceSettings
    let mount: MountAdjustment
    let playing: Bool
    let identity: ObjectIdentifier
    let status: RoadStatus
    func makeNSView(context:Context)->RoadSurface {RoadSurface(clock:clock,status:status)}
    func updateNSView(_ view:RoadSurface,context:Context){view.bind(settings,mount:mount,playing:playing,identity:identity)}
    static func dismantleNSView(_ view:RoadSurface,coordinator:()){view.stop()}
}

/// GPU reprojection and Core Graphics overlays are a single work item.
/// One request runs while a pending request tracks the latest playhead.
/// Neither the playhead nor individual frames invalidate the inspector tree.
@MainActor final class RoadSurface: NSView {
    private struct Request {
        let scene:RoadScene
        let epoch:UInt64
        let frames:RoadFrames
    }
    private let subscription=UUID()
    private weak var clock:RouteClock?
    private let status:RoadStatus
    private let image=CALayer()
    private var settings:InferenceSettings?
    private var mount=MountAdjustment.zero
    private var playing=false
    private var identity:ObjectIdentifier?
    private var previous:Request?
    private var pending:Request?
    private var work:Task<Void,Never>?
    #if DEBUG
    private(set) var displayed:RoadPicture?
    private(set) var rendered=0
    #endif

    fileprivate init(clock:RouteClock,status:RoadStatus) {
        self.clock=clock;self.status=status
        super.init(frame:.zero)
        wantsLayer=true; image.contentsGravity = .resizeAspect
        layer?.addSublayer(image)
        setAccessibilityElement(true);setAccessibilityRole(.image)
        clock.subscribeToMedia(subscription) {[weak self] t in self?.request(at:t)}
    }
    required init?(coder:NSCoder){nil}
    func bind(_ value:InferenceSettings,mount:MountAdjustment,playing:Bool,identity:ObjectIdentifier) {
        guard settings != value || self.mount != mount || self.playing != playing || self.identity != identity else {return}
        self.mount=mount
        settings=value; self.playing=playing; self.identity=identity
        if let clock { request(at:clock.time,force:true) }
    }
    func stop() {
        clock?.unsubscribe(subscription);clock=nil;previous=nil;pending=nil
        work?.cancel();work=nil;image.contents=nil
    }
    override func layout() {
        super.layout()
        CATransaction.begin();CATransaction.setDisableActions(true)
        image.frame=bounds
        CATransaction.commit()
        if let clock {request(at:clock.time)}
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let clock {request(at:clock.time)}
    }
    private func request(at t:Double,force:Bool=false) {
        guard let clock, let drive=clock.drive, let settings, bounds.width>=1,bounds.height>=1,t.isFinite else {return}
        let next=RoadScene(drive:drive,time:t,settings:settings,size:bounds.size,scale:Double(window?.backingScaleFactor ?? 1),mount:mount)
        let frames=RoadFrames.resolve(drive.media,at:t,source:settings.source)
        if let old=previous {
            if old.epoch != clock.discontinuity || old.scene.drive.plan !== drive.plan {
                work?.cancel()
                status.observations=nil
                status.observation=nil
                CATransaction.begin();CATransaction.setDisableActions(true)
                image.contents=nil
                CATransaction.commit()
            } else if !force, old.scene.drive === drive, old.scene.settings == settings,
                      old.scene.size == next.size, old.scene.scale == next.scale,
                      frames==old.frames, frames.reference != nil || (old.scene.time*30).rounded(.down)==(t*30).rounded(.down) {
                return
            }
        }
        let request=Request(scene:next,epoch:clock.discontinuity,frames:frames)
        previous=request;pending=request
        if work==nil {renderLatest()}
    }

    private func renderLatest() {
        guard let request=pending else {return}
        pending=nil
        work=Task { [weak self] in
            let result:Result<RoadPicture,Error>
            do {
                result = .success(try await MediaWorkers.playback.run { try request.scene.draw() })
            } catch {result = .failure(error)}
            guard let self,let clock=self.clock else {return}
            defer { self.work=nil; self.renderLatest() }
            guard !Task.isCancelled, request.epoch==clock.discontinuity,
                  request.scene.drive.plan === clock.drive?.plan, request.scene.settings==self.settings,
                  request.scene.mount==self.mount else {return}
            switch result {
            case .success(let picture):
                CATransaction.begin();CATransaction.setDisableActions(true)
                self.image.contents=picture.image
                CATransaction.commit()
                self.setAccessibilityLabel("전방 추론 · "+picture.detail)
                if self.toolTip != picture.detail { self.toolTip=picture.detail }
                if self.status.source != picture.source {self.status.source=picture.source}
                if self.status.note != picture.note {self.status.note=picture.note}
                if self.status.observation != picture.observation {self.status.observation=picture.observation}
                self.status.observations=picture.observations
                if self.status.error != nil {self.status.error=nil}
                #if DEBUG
                self.displayed=picture;self.rendered += 1
                #endif
            case .failure(let error):
                self.image.contents=nil
                self.status.observations=nil
                self.status.observation=nil
                self.status.error=error.localizedDescription
            }
        }
    }
}
