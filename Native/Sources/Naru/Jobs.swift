import SwiftUI

@MainActor @Observable final class Trial: Identifiable {
    let id = UUID()
    let name:String
    let result:String
    let finish:()->Void
    var state = "대기"
    var count = 0
    var task:Task<Void,Never>?
    init(_ name:String,_ result:String,finish:@escaping ()->Void) {
        self.name=name; self.result=result; self.finish=finish
    }
    func run(fail:Bool) {
        guard task == nil else {return}
        state="진행 중"; count=0
        task=Task {
            defer { task=nil }
            for n in 1...40 {
                do { try await Task.sleep(for:.milliseconds(100)) }
                catch { state="취소됨"; return }
                if fail && n==20 { state="실패 · 테스트 오류 주입, 변경 없음"; return }
                count=n
            }
            finish(); state="완료"
        }
    }
    var symbol:String {
        if task != nil {return "circle.dotted"}
        if count == 40 {return "checkmark.circle"}
        return state=="취소됨" ? "stop.circle" : "exclamationmark.triangle"
    }
}
@MainActor @Observable final class Jobs {
    var list:[Trial]=[]
    var failNext=false
    func start(_ name:String,_ result:String,finish:@escaping ()->Void = {}) {
        let trial=Trial(name,result,finish:finish)
        list.insert(trial,at:0)
        trial.run(fail:failNext)
        failNext=false
    }
}
struct JobMenu:View {
    @Environment(Jobs.self) var jobs
    @State var show=false
    var body:some View {
        Button("작업",systemImage:jobs.list.contains(where:{$0.task != nil}) ? "clock.arrow.circlepath" : "checklist"){show.toggle()}
            .popover(isPresented:$show) {
                VStack(alignment:.leading) {
                    Text("작업 센터 · 합성 테스트").font(.headline)
                    Text("진행률은 시뮬레이션 단계입니다. 실제 파일은 생성하지 않습니다.").font(.caption).foregroundStyle(.secondary)
                    if jobs.list.isEmpty { Text("작업 없음").padding() }
                    else {
                        List(jobs.list) { task in
                            VStack(alignment:.leading) {
                                Label(task.name,systemImage:task.symbol)
                                HStack {
                                    Text(task.state).font(.caption)
                                    Spacer()
                                    if task.task != nil { Button("취소"){ task.task?.cancel() } }
                                    else if task.count < 40 {Button("재시도"){task.run(fail:false)}}
                                }
                                if task.task != nil {ProgressView(value:Double(task.count),total:40)}
                                if task.count==40 {Text(task.result).font(.caption).textSelection(.enabled)}
                            }.padding(.vertical,4)
                        }.frame(height:260)
                    }
                }.padding().frame(width:360)
            }.onChange(of:jobs.list.first?.id){show=true}
    }
}
