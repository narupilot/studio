import SwiftUI

typealias ReportProgress = @Sendable (Double) -> Void
typealias JobOperation = @MainActor (@escaping ReportProgress) async throws -> Void

@MainActor @Observable final class StudioJob:Identifiable {
    let id=UUID()
    let name:String
    var operation:JobOperation?
    var task:Task<Void,Never>?
    var state="대기"
    var progress:Double?
    var complete=false
    init(_ name:String,operation:@escaping JobOperation){self.name=name;self.operation=operation}
    var symbol:String {
        if task != nil {return "clock.arrow.circlepath"}
        if complete {return "checkmark.circle"}
        return state=="취소됨" ? "stop.circle" : "exclamationmark.triangle"
    }
    func run(){
        guard task==nil,let operation else{return}
        state="진행 중";progress=nil
        task=Task {
            defer {task=nil}
            do {
                try Task.checkCancellation()
                try await operation { [weak self] value in
                    Task { @MainActor in
                        guard value.isFinite,self?.task != nil else{return}
                        self?.progress=max(0,min(1,value))
                    }
                }
                complete=true;state="완료";self.operation=nil
            } catch {
                state=Task.isCancelled || error is CancellationError ? "취소됨" : "실패 · "+error.localizedDescription
            }
        }
    }
}
@MainActor @Observable final class Jobs {
    var list:[StudioJob]=[]
    @discardableResult func submit(_ name:String,operation:@escaping JobOperation)->StudioJob {
        let job=StudioJob(name,operation:operation)
        list.insert(job,at:0)
        if list.count>40,let i=list.lastIndex(where:{$0.complete}){list.remove(at:i)}
        job.run()
        return job
    }
}
struct JobMenu:View {
    @Environment(Jobs.self) var jobs
    @State var show=false
    var body:some View {
        Button("작업",systemImage:jobs.list.contains(where:{$0.task != nil}) ? "clock.arrow.circlepath" : "checklist"){show.toggle()}
            .popover(isPresented:$show) {
                VStack(alignment:.leading) {
                    Text("작업 센터").font(.headline)
                    Button("완료한 작업 지우기"){jobs.list.removeAll{$0.complete}}.disabled(!jobs.list.contains{$0.complete})
                    if jobs.list.isEmpty { Text("작업 없음").padding() }
                    else {
                        List(jobs.list) { task in
                            VStack(alignment:.leading) {
                                Label(task.name,systemImage:task.symbol)
                                HStack {
                                    Text(task.state).font(.caption)
                                    Spacer()
                                    if task.task != nil { Button("취소"){ task.task?.cancel() } }
                                    else if !task.complete {Button("재시도"){task.run()}}
                                }
                                if task.task != nil {ProgressView(value:task.progress)}

                            }.padding(.vertical,4)
                        }.frame(height:260)
                    }
                }.padding().frame(width:360)
            }.onChange(of:jobs.list.first?.id){show=true}
    }
}
