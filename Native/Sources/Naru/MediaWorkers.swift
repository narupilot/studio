import Foundation

/// AVAssetReader can wait for work that needs a free cooperative worker.
/// A task waiting for a frame must suspend *before* entering the synchronous
/// decoder. A semaphore or a queue.sync on the caller still occupies a core.
///
/// Run the original Swift job on bounded, independent threads. This preserves
/// cancellation (including inside an access-unit scan), task locals and priority.
/// No frame data is stored in the executor.
final class MediaWorkers: TaskExecutor, @unchecked Sendable {
    static let playback = MediaWorkers(name: "naru.media", limit: 4, qos: .userInitiated)
    static let thumbnails = MediaWorkers(name: "naru.thumbnails", limit: 1, qos: .utility)
    static let export = MediaWorkers(name: "naru.export", limit: 1, qos: .utility)

    private let name: String
    private let limit: Int
    private let qos: QualityOfService
    private let condition = NSCondition()
    private var pending: [UnownedJob] = []
    private var workers = 0
    private var idle = 0

    private init(name: String, limit: Int, qos: QualityOfService) {
        self.name = name
        self.limit = limit
        self.qos = qos
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let work = UnownedJob(job)
        condition.lock()
        pending.append(work)
        if pending.count > idle && workers < limit {
            workers += 1
            let thread = Thread { [self] in drain() }
            thread.qualityOfService = qos
            thread.name = name
            thread.start()
        }
        condition.signal()
        condition.unlock()
    }

    private func next() -> UnownedJob? {
        condition.lock()
        defer { condition.unlock() }
        while pending.isEmpty {
            idle += 1
            let woken = condition.wait(until: Date(timeIntervalSinceNow: 10))
            idle -= 1
            if !woken && pending.isEmpty {
                workers -= 1
                return nil
            }
        }
        return pending.removeFirst()
    }

    private func drain() {
        let executor = asUnownedTaskExecutor()
        while let work = next() {
            autoreleasepool { work.runSynchronously(on: executor) }
        }
    }

    func run<Value>(_ work: @Sendable () throws -> Value) async throws -> Value {
        try await withTaskExecutorPreference(self, isolation: nil) {
            try Task.checkCancellation()
            let value = try work()
            try Task.checkCancellation()
            return value
        }
    }
}
