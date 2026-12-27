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
        task=Task { [weak self] in
            guard let self else{return}
            defer {self.task=nil}
            do {
                try Task.checkCancellation()
                try await operation { [weak self] value in
                    Task { @MainActor in
                        guard value.isFinite,self?.task != nil else{return}
                        self?.progress=max(0,min(1,value))
                    }
                }
                self.complete=true;self.state="완료";self.operation=nil
            } catch {
                self.state=Task.isCancelled || error is CancellationError ? "취소됨" : "실패 · "+error.localizedDescription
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
struct JobList:View {
    let jobs:Jobs
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text("작업 센터").font(.headline)
                Spacer()
                if jobs.list.contains(where:{$0.complete}) {
                    Button("완료한 작업 지우기"){jobs.list.removeAll{$0.complete}}
                        .controlSize(.small)
                }
            }
            if jobs.list.isEmpty {
                Text("진행 중인 작업 없음").foregroundStyle(.secondary).padding(.vertical,14)
            } else {
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:12) {
                        ForEach(jobs.list) { task in
                            VStack(alignment:.leading,spacing:4) {
                                Label(task.name,systemImage:task.symbol).lineLimit(2).truncationMode(.middle)
                                HStack {
                                    Text(task.state).font(.caption).textSelection(.enabled)
                                    Spacer()
                                    if task.task != nil {
                                        if let progress=task.progress {Text(progress,format:.percent.precision(.fractionLength(0))).monospacedDigit()}
                                        Button("취소"){task.task?.cancel()}
                                    } else if !task.complete {Button("재시도"){task.run()}}
                                }.controlSize(.small)
                                if task.task != nil {ProgressView(value:task.progress).progressViewStyle(.linear)}
                            }.padding(.vertical,4)
                            Divider()
                        }
                    }
                }.frame(height:min(320,CGFloat(jobs.list.count)*96))
            }
        }.padding(16).frame(width:360)
    }
}
