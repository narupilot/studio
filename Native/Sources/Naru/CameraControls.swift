import SwiftUI

/// The camera toolbar changes only presentation. It never selects a different
/// camera, recentres an image, or changes the user's zoom and pan.
struct CameraTools: View {
    @Binding var settings: CameraOverlay
    let clock: RouteClock
    let source: String
    @State private var options=false
    var body: some View {
        HStack(spacing:6) {
            Button {settings.enabled.toggle()} label: {
                HStack(spacing:3) {
                    Image(systemName:settings.enabled ? "checkmark.circle.fill":"circle")
                    Text("Mici").fontWeight(.medium)
                }.foregroundStyle(settings.enabled ? Color.accentColor : Color.secondary)
            }
            .help("Mici 오버레이 켜기 또는 끄기")
            .accessibilityLabel("Mici 오버레이").accessibilityValue(settings.enabled ? "켬":"끔")
            .accessibilityIdentifier("camera.mici").reviewControl("camera.mici")
            Button {options.toggle()} label: {
                Image(systemName:"slider.horizontal.3")
            }
            .help("차선, 경로, 차량 표시와 장착 보정").accessibilityLabel("오버레이 설정")
            .accessibilityIdentifier("camera.options").reviewControl("camera.options")
            .popover(isPresented:$options,arrowEdge:.bottom) {
                CameraOverlayControls(settings:$settings,clock:clock,source:source)
                    .buttonStyle(.automatic).font(.body).frame(width:228).padding(14)
            }
        }.fixedSize()
    }
}

struct CameraOverlayControls: View {
    @Binding var settings: CameraOverlay
    let clock: RouteClock
    let source: String

    @State private var records=false
    private var showVehicles: Bool {
        !settings.layers.isDisjoint(with:[.primary,.secondary,.modelLeads,.traffic])
    }
    private func title(_ layer:InferenceLayer) -> String {
        switch layer {
        case .primary: "주 선행차 · P"
        case .secondary: "다른 선행차 · 2"
        case .modelLeads: "모델 선행차 후보 · M?"
        case .traffic: "레이더 이동체 추정 · R?"
        case .labels: "거리"
        case .relativeAcceleration: "상대가속도 · Δa"
        default: layer.title
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Toggle("Mici 오버레이",isOn:$settings.enabled).fontWeight(.semibold)
                    .accessibilityIdentifier("camera.overlay")
                Spacer(minLength:2)
                if settings.enabled {
                    Button("기본값") {settings=CameraOverlay(enabled:true)}
                        .buttonStyle(.link).controlSize(.small)
                        .help("표시 항목만 Mici 기본값으로 복원")
                }
            }
            if settings.enabled {
                ForEach(CameraOverlay.choices,id:\.self) { layer in
                    if layer == .primary {
                        Toggle("제어 해제 중에도 차선과 경로 표시",isOn:$settings.showWhileInactive)
                            .controlSize(.small).reviewControl("inference.camera.inactive")
                        Divider()
                        HStack {
                            Text("추가 관측 정보").font(.caption).foregroundStyle(.secondary)
                            Spacer(minLength:0)
                            Button("모델만") {settings.layers.showModelVehicles()}
                                .buttonStyle(.link).controlSize(.small).reviewControl("camera.modelOnly")
                            Button("모두 켜기") {
                                settings.layers.formUnion([.primary,.secondary,.modelLeads,.traffic,.labels,.relativeAcceleration])
                            }.buttonStyle(.link).controlSize(.small).reviewControl("camera.observations")
                        }
                    }
                    let id="inference.camera."+layer.rawValue
                    Toggle(title(layer),isOn:Binding(get:{settings.layers.contains(layer)},set:{ enabled in
                        if enabled {settings.layers.insert(layer)} else {settings.layers.remove(layer)}
                    }))
                    .disabled((layer == .labels || layer == .relativeAcceleration) && !showVehicles)
                    .accessibilityIdentifier(id).reviewControl(id)
                }
            }
            if settings.enabled && settings.layers.contains(.modelLeads) {
                Button("기록된 모델 예측과 확률") {records.toggle()}
                    .buttonStyle(.link).controlSize(.small).reviewControl("camera.records")
                    .popover(isPresented:$records) {CameraLeadRecordView(clock:clock,source:source)}
            }
            Divider()
            MountButton(clock:clock,source:source)
            if settings.enabled {ProjectionStatus(clock:clock,source:source)}
        }.toggleStyle(.checkbox)
    }
}

/// Inspect the stamp directly. Never recalculate traffic or draw a bitmap
/// on the main actor just to show readiness in a Studio layer inspector.
private struct ProjectionStatus: View {
    let clock:RouteClock
    let source:String
    private var issue:String? {
        guard let drive=clock.drive,drive.readyTimes else {return "영상 준비 중"}
        guard let stamp=drive.media.nearestStamp(source,at:clock.time) else {return "대응 프레임 없음"}
        do {_=try CameraRegistration(drive,stamp:stamp,mount:clock.mount.adjustment)}
        catch {return error.localizedDescription}
        return nil
    }
    var body:some View {
        if let issue {
            Label(issue,systemImage:"viewfinder").font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal:false,vertical:true)
        }
    }
}

struct MountButton: View {
    let clock: RouteClock
    var source="Road"
    var compact=false
    @State private var editing=false
    var body: some View {
        let adjusted=clock.mount.adjustment != .zero
        Button {editing.toggle()} label:{
            if compact {
                Image(systemName:"scope").foregroundStyle(adjusted ? Color.accentColor : Color.primary)
            } else {
                Label(adjusted ? "장착 보정 · 조정됨":"장착 보정",systemImage:"scope")
            }
        }.controlSize(.small)
        .accessibilityLabel("장착 보정").accessibilityValue(adjusted ? "수동 조정 적용":"기록값 사용")
        .accessibilityIdentifier("camera.mount").reviewControl("camera.mount")
        .help("이 주행 기록의 카메라와 주행 추론에 함께 적용")
        .popover(isPresented:$editing) {
            MountControls(clock:clock,source:source)
                .buttonStyle(.automatic).font(.body).frame(width:315).padding(14)
                .onDisappear {clock.mount.flush()}
        }
    }
}

private struct MountControls: View {
    let clock: RouteClock
    let source: String
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text("장착 보정").font(.headline)
                Spacer()
                Button("기록값으로 복원"){clock.mount.set(.zero)}
                    .disabled(clock.mount.adjustment == .zero).reviewControl("mount.reset")
            }
            CalibrationReadout(clock:clock,source:source)
            Divider()
            Text("기록값에서 각도 조정").foregroundStyle(.secondary).font(.caption)
            row("롤",\.roll)
            row("피치",\.pitch)
            row("요",\.yaw)
            Divider()
            Text("카메라 위치 조정 · 위, 오른쪽, 앞이 양수").foregroundStyle(.secondary).font(.caption)
            row("높이",\.height,angle:false)
            row("좌우",\.right,angle:false)
            row("앞뒤",\.forward,angle:false)
            Divider()
            Text("노면 표시 시작 거리 · 0 m는 전체 표시").font(.caption).foregroundStyle(.secondary)
            HStack {
                let limit=Binding(get:{clock.mount.adjustment.roadStart},set:{ value in
                    var next=clock.mount.adjustment
                    next.roadStart=value
                    clock.mount.set(next)
                })
                Slider(value:Binding(get:{limit.wrappedValue},set:{limit.wrappedValue=($0*10).rounded()/10}),in:0...10)
                    .accessibilityLabel("노면 표시 시작 거리")
                Text("\(limit.wrappedValue, specifier:"%.1f") m").monospacedDigit().frame(width:56,alignment:.trailing)
                Stepper("노면 표시 시작 거리",value:limit,in:0...10,step:0.1).labelsHidden()
            }.help("보닛 위의 차선과 경로, 버드아이의 가까운 배경만 부드럽게 가립니다. 원본 영상은 자르지 않습니다.")
            Divider()
            Text("이 주행의 협각·광각, 주행 추론과 Studio에 함께 적용합니다. 원본과 기기 설정은 유지됩니다.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }.controlSize(.small)
    }

    private func row(_ title:String, _ key:WritableKeyPath<MountAdjustment,Double>,angle:Bool=true) -> some View {
        let scale=angle ? 1.0:100.0
        let bound=angle ? 15.0:100.0
        let step=angle ? 0.05:1.0
        let unit=angle ? "°":"cm"
        let value=Binding<Double>(get:{clock.mount.adjustment[keyPath:key]*scale},set:{raw in
            guard raw.isFinite else {return}
            var next=clock.mount.adjustment
            next[keyPath:key]=min(bound,max(-bound,raw))/scale
            clock.mount.set(next)
        })
        return HStack(spacing:6) {
            Text(title).frame(width:36,alignment:.leading)
            Slider(value:Binding(get:{value.wrappedValue},set:{value.wrappedValue=($0/step).rounded()*step}),
                   in:-bound...bound)
                .accessibilityLabel(title).accessibilityValue(String(format:"%.2f %@",value.wrappedValue,unit))
            TextField(title,value:value,format:.number.precision(.fractionLength(0...2)))
                .multilineTextAlignment(.trailing).monospacedDigit().frame(width:58)
                .accessibilityLabel(title+" "+unit).reviewControl("mount."+title)
            Text(unit).fixedSize().frame(width:25,alignment:.leading).foregroundStyle(.secondary)
            Stepper(title,value:value,in:-bound...bound,step:step).labelsHidden()
        }
    }
}

/// Keep frame updates out of the numeric editors.
private struct CalibrationReadout: View {
    let clock:RouteClock
    let source:String
    var body:some View {
        Group {
            if let drive=clock.drive, let ns=drive.media.nearestStamp(source,at:clock.time)?.captureNS,
               let sample=drive.calibration(at:ns) {
                let angles=sample.rotation*(180/Double.pi)
                VStack(alignment:.leading,spacing:3) {
                    Text(String(format:"기록 높이 %.2f m  ·  광각 회전 %@",sample.height,
                                sample.wideRotation == nil ? "없음":"기록됨"))
                    Text(String(format:"롤 %+.2f°   피치 %+.2f°   요 %+.2f°",angles.x,angles.y,angles.z))
                }
            } else {
                Text("현재 프레임에 유효한 장착 기록이 없습니다.\n기록이 있는 구간에서만 보정합니다.")
            }
        }.monospacedDigit().font(.caption).foregroundStyle(.secondary).frame(minHeight:34)
    }
}
