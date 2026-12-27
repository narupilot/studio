import Foundation
import Observation

/// Inspect original samples, never a reduced plot. A pointer far from the
/// playhead uses an independent, cancellable scalar reader shared by all plots.
@MainActor @Observable final class SignalCursor {
    private(set) var data: DriveData?
    private(set) var pending = false
    private(set) var error: String?
    @ObservationIgnored private var owner: RoutePlan?
    @ObservationIgnored private var resolver: RoutePlan?
    @ObservationIgnored private var requested = Set<String>()
    @ObservationIgnored private(set) var task: Task<Void,Never>?
    deinit { task?.cancel() }

    func reset() {
        task?.cancel()
        task = nil
        data = nil
        resolver = nil
        owner = nil
        requested = []
        error = nil
        pending = false
    }

    private func contains(_ data: DriveData?, _ time: Double, _ paths: Set<String>) -> Bool {
        guard let data else { return false }
        if data.gap?.contains(time) == true { return true }
        return data.slices.contains { $0.start <= time && time <= $0.end && $0.demand.paths.isSuperset(of:paths) }
    }

    func inspect(_ time: Double?, source: DriveData?, paths: Set<String>) {
        task?.cancel()
        task = nil
        if error != nil { error = nil }
        if source?.plan !== owner || paths != requested {
            reset()
            owner = source?.plan
            requested = paths
        }
        guard let source, source.readyTimes, source.hasLogs, let time, time.isFinite,
              time >= 0, !paths.isEmpty, !contains(source,time,paths), !contains(data,time,paths) else {
            if pending { pending = false }
            return
        }
        let reader=resolver ?? RoutePlan(source.plan.files,dbc:source.plan.dbcURL)
        resolver=reader
        if !pending {pending=true}
        task=Task { [weak self] in
            do {
                try await Task.sleep(for:.milliseconds(65))
                let demand=StreamDemand(paths:paths,browse:false,cameras:false,positions:false)
                let window=try await reader.snapshot(at:time,demand:demand)
                try Task.checkCancellation()
                self?.data=window
            } catch is CancellationError {return}
            catch {
                guard !Task.isCancelled else{return}
                self?.error=error.localizedDescription
                self?.data=nil
            }
            self?.pending=false
        }
    }

    func value(_ path:String, at time:Double, source:DriveData) -> Double? {
        if let value=source.value(path,at:time) {return value}
        guard source.plan === owner,requested.contains(path),let data,contains(data,time,requested) else{return nil}
        return data.value(path,at:time)
    }
}
