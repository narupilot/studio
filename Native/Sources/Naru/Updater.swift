import SwiftUI
import Sparkle

struct ProductVersion: Comparable {
    let major:Int,minor:Int,patch:Int
    init?(_ string:String) {
        let parts=string.split(separator:".",omittingEmptySubsequences:false)
        guard parts.count==3,let a=Int(parts[0]),let b=Int(parts[1]),let c=Int(parts[2]),
              (0...9998).contains(a),(0...99).contains(b),(0...99).contains(c),
              "\(a).\(b).\(c)"==string else{return nil}
        major=a;minor=b;patch=c
    }
    var build:String {"\(major+1).\(minor).\(patch)"}
    static func < (lhs:Self,rhs:Self)->Bool {
        (lhs.major,lhs.minor,lhs.patch)<(rhs.major,rhs.minor,rhs.patch)
    }
    static func permits(current:String,next:String,build:String,url:URL?)->Bool {
        guard let old=Self(current),let new=Self(next),new>old,build==new.build else{return false}
        return url?.absoluteString=="https://github.com/narupilot/studio/releases/download/v\(next)/naru-studio-\(next)-arm64.zip"
    }
}

enum UpdateStage:String {
    case idle="업데이트 확인",checking="확인 중",available="업데이트 가능",downloading="다운로드 중"
    case verifying="패키지 검증 중",ready="종료 시 설치 예정",installing="설치 중",current="최신 버전",failed="업데이트 실패",blocked="설치 대기"
    var icon:String {
        switch self {
        case .idle:return "arrow.clockwise"
        case .checking:return "clock"
        case .available:return "arrow.down.circle"
        case .downloading:return "arrow.down.to.line"
        case .verifying:return "checkmark.shield"
        case .ready:return "shippingbox"
        case .installing:return "gearshape.2"
        case .current:return "checkmark.circle"
        case .failed:return "exclamationmark.triangle"
        case .blocked:return "pause.circle"
        }
    }
}

@MainActor final class UpdateCenter:NSObject,ObservableObject,SPUUpdaterDelegate {
    static let shared=UpdateCenter()
    @Published var stage=UpdateStage.idle
    @Published var message=""
    @Published var version=""
    @Published var automatic=true
    @Published var notes=""
    @Published private(set) var canCheck=false
    private var observation:NSKeyValueObservation?
    var actionable:Bool {pending != nil || canCheck}
    var actionTitle:String {
        switch stage {
        case .failed:return "다시 시도"
        case .ready:return "지금 설치하고 재시작"
        case .blocked:return "설치 재개"
        default:return "업데이트 확인…"
        }
    }
    private var controller:SPUStandardUpdaterController?
    private var pending:(()->Void)?
    private let windows=NSHashTable<Session>.weakObjects()
    var installed:String {Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "—"}
    func register(_ session:Session) {
        windows.add(session)
        guard controller==nil,Bundle.main.bundleIdentifier=="studio.narupilot.app" else{return}
        let c=SPUStandardUpdaterController(startingUpdater:false,updaterDelegate:self,userDriverDelegate:nil)
        controller=c
        observation=c.updater.observe(\.canCheckForUpdates,options:[.initial,.new]){[weak self] updater,_ in
            Task { @MainActor in self?.canCheck=updater.canCheckForUpdates }
        }
        c.startUpdater()
        automatic=c.updater.automaticallyChecksForUpdates
        if automatic && c.updater.canCheckForUpdates {c.updater.checkForUpdatesInBackground()}
    }
    func enable(_ value:Bool){
        automatic=value
        controller?.updater.automaticallyDownloadsUpdates=value
        controller?.updater.automaticallyChecksForUpdates=value
    }
    static func protected(_ session:Session)->Bool {
        !session.studio.saved || session.bench.dirty || session.devices || session.exportSheet ||
        session.clock.playing || session.jobs.list.contains{$0.task != nil}
    }
    var busy:Bool { windows.allObjects.contains(where:Self.protected) || NSApp.windows.contains{$0.attachedSheet != nil} }
    func check(){
        if let action=pending {
            if busy {waitForSave();return}
            pending=nil;stage = .installing;action();return
        }
        guard let controller else {stage = .failed;message="앱 번들에서 실행하세요.";return}
        guard controller.updater.canCheckForUpdates else{return}
        stage = .checking;message=""
        controller.checkForUpdates(nil)
    }
    private func waitForSave(){
        stage = .blocked
        message="편집 내용을 저장하고 재생과 작업을 마친 뒤 설정에서 설치를 재개하세요."
        let alert=NSAlert()
        alert.messageText=stage.rawValue
        alert.informativeText=message
        alert.runModal()
    }
    func updater(_ updater:SPUUpdater,shouldProceedWithUpdate item:SUAppcastItem,updateCheck:SPUUpdateCheck) throws {
        guard ProductVersion.permits(current:installed,next:item.displayVersionString,build:item.versionString,url:item.fileURL)
        else {throw DriveFailure("공식 배포 경로 또는 버전이 올바르지 않습니다.")}
    }
    func updater(_ updater:SPUUpdater,didFindValidUpdate item:SUAppcastItem){
        version=item.displayVersionString;stage = .available;message=""
        notes=String((item.itemDescription ?? "").prefix(1800))
    }
    func updaterDidNotFindUpdate(_ updater:SPUUpdater,error:Error){stage = .current;message=""}
    func updater(_ updater:SPUUpdater,willDownloadUpdate item:SUAppcastItem,with request:NSMutableURLRequest){stage = .downloading}
    func updater(_ updater:SPUUpdater,didDownloadUpdate item:SUAppcastItem){stage = .verifying}
    func updater(_ updater:SPUUpdater,willInstallUpdate item:SUAppcastItem){stage = .installing}
    func updater(_ updater:SPUUpdater,willInstallUpdateOnQuit item:SUAppcastItem,immediateInstallationBlock handler:@escaping ()->Void)->Bool {
        stage = .ready;version=item.displayVersionString
        notes=String((item.itemDescription ?? "").prefix(1800))
        pending=handler
        return true
    }
    func updater(_ updater:SPUUpdater,shouldPostponeRelaunchForUpdate item:SUAppcastItem,untilInvokingBlock handler:@escaping ()->Void)->Bool {
        guard busy else{return false}
        pending=handler;waitForSave();return true
    }
    func updaterShouldRelaunchApplication(_ updater:SPUUpdater)->Bool { !busy }
    func updater(_ updater:SPUUpdater,didAbortWithError error:Error){
        if (error as NSError).code==1001 && (error as NSError).domain==SUSparkleErrorDomain {stage = .current;return}
        pending=nil;stage = .failed;message=error.localizedDescription
    }
    func userDidCancelDownload(_ updater:SPUUpdater){stage = .idle;message=""}
}

struct UpdateNotice:View {
    @ObservedObject private var center=UpdateCenter.shared
    var body:some View {
        if center.stage == .ready || center.stage == .blocked {
            HStack {
                Label("naru studio "+center.version+" · "+center.stage.rawValue,systemImage:center.stage.icon)
                Spacer()
                SettingsLink {Text("변경 사항")}
                Button(center.actionTitle){center.check()}
            }.font(.callout).padding(6)
        }
    }
}
struct UpdateSettings:View {
    @ObservedObject private var center=UpdateCenter.shared
    var body:some View {
        Toggle("자동으로 업데이트 확인 및 다운로드",isOn:Binding(get:{center.automatic},set:center.enable))
        Label(center.stage.rawValue,systemImage:center.stage.icon)
        Text("설치 버전 \(center.installed)" + (center.version.isEmpty ? "" : " → "+center.version)).monospacedDigit()
        if !center.message.isEmpty {Text(center.message).font(.caption).fixedSize(horizontal:false,vertical:true)}
        if !center.notes.isEmpty {
            ScrollView {Text(center.notes).font(.callout).textSelection(.enabled)}.frame(maxHeight:130)
        }
        Button(center.actionTitle){center.check()}.disabled(!center.actionable)
    }
}
