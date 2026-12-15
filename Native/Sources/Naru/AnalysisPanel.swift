import SwiftUI
import AppKit

private struct AnalysisRequest: Hashable {
    let path: String
    let other: String
    let comparison: Bool
    let transform: AnalysisTransform
    let start: Double
    let end: Double
    let planID: ObjectIdentifier?
}

private struct AnalysisResult {
    var points: [AnalysisPoint] = []
    var stats: AnalysisStats?
    var spectrum: [SpectrumPoint] = []
    var correlation: Double?
}

struct AnalysisPanel: View {
    let clock: RouteClock
    let initialPath: String
    @Environment(\.dismiss) private var dismiss
    @State private var path = ""
    @State private var other = ""
    @State private var comparison = false
    @State private var transform = AnalysisTransform.raw
    @State private var result = AnalysisResult()
    @State private var loading = false
    @State private var notice: String?
    @State private var failure: String?
    @State private var frozenRange: ClosedRange<Double>?
    @State private var prepared: DriveData?
    @State private var preparedPlan: ObjectIdentifier?

    private var paths: [String] { clock.drive?.paths ?? BenchSignal.all.map(\.path) }
    private var request: AnalysisRequest {
        let range = frozenRange ?? clock.analysis
        return AnalysisRequest(path: path, other: other, comparison: comparison, transform: transform,
                               start: range.lowerBound, end: range.upperBound,
                               planID: clock.drive.map{ObjectIdentifier($0.plan)})
    }

    nonisolated private static func load(_ request: AnalysisRequest, drive: DriveData?, comparisonDrive: DriveData?) -> AnalysisResult {
        guard !request.path.isEmpty, request.end >= request.start else { return AnalysisResult() }
        let range = request.start...request.end
        func read(_ path: String, source: DriveData?) -> [AnalysisPoint] {
            guard !path.isEmpty else { return [] }
            if let source {
                return AnalysisEngine.cleaned(source.points(path, in: range).map { AnalysisPoint(t: $0.t, value: $0.value) })
            }
            var points: [AnalysisPoint] = []
            let step = 0.05
            let n = min(200_000, max(0, Int((range.upperBound - range.lowerBound) / step)))
            for i in 0...n {
                let t = range.lowerBound + Double(i) * step
                if let value = sample(path, at: t) { points.append(AnalysisPoint(t: t, value: value)) }
            }
            return points
        }
        let raw: [AnalysisPoint]
        if drive == nil && request.comparison {
            // Fixture comparison uses the same synthetic offset as the plot.
            raw = read(request.path, source: nil).map { p in
                let offset: Double
                if request.path.contains("vEgo") { offset = 2.5 * cos(p.t / 12) }
                else if request.path.contains("steeringAngle") { offset = 3 * cos(p.t / 7) }
                else if request.path.contains("aEgo") { offset = 0.15 * sin(p.t / 8) }
                else { offset = 2 }
                return AnalysisPoint(t: p.t, value: p.value + offset)
            }
        } else if request.comparison && comparisonDrive == nil {
            raw = []
        } else {
            raw = read(request.path, source: request.comparison ? comparisonDrive : drive)
        }
        let points = AnalysisEngine.transform(raw, request.transform)
        let second = AnalysisEngine.transform(read(request.other, source: drive), request.transform)
        return AnalysisResult(points: points, stats: AnalysisEngine.statistics(points),
                              spectrum: AnalysisEngine.spectrum(points),
                              correlation: request.other.isEmpty ? nil : AnalysisEngine.correlation(points, second))
    }

    private func export(_ spectrum: Bool) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = spectrum ? "spectrum.csv" : "analysis.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let points = result.points, bins = result.spectrum
        Task {
            let error = await Task.detached(priority: .utility) { () -> String? in
                do {
                    var csv = spectrum ? "frequency_hz,power_per_hz\n" : "time_s,value\n"
                    if spectrum {
                        for p in bins { csv += "\(p.frequency),\(p.power)\n" }
                    } else {
                        for p in points { csv += "\(p.t),\(p.value)\n" }
                    }
                    try Data(csv.utf8).write(to: url, options: .atomic)
                    return nil
                } catch { return error.localizedDescription }
            }.value
            notice = error.map { "CSV 저장 실패 · " + $0 } ?? "CSV를 저장했습니다."
        }
    }

    var body: some View {
        let current = request
        let drive = clock.drive
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("신호 분석 도구").font(.title2.bold())
                Spacer()
                Button("닫기") { dismiss() }
            }
            Text("분석 구간 · \(current.start, specifier: "%.2f")–\(current.end, specifier: "%.2f") s")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Picker("신호", selection: $path) {
                ForEach(paths, id: \.self) { Text($0).tag($0) }
            }
            Picker("변환", selection: $transform) {
                ForEach(AnalysisTransform.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            Toggle("비교 주행 분석", isOn: $comparison)
                .disabled(clock.drive != nil && clock.drive?.comparison == nil)
            Picker("상관 분석 신호", selection: $other) {
                Text("선택 안 함").tag("")
                ForEach(paths, id: \.self) { Text($0).tag($0) }
            }
            if loading { ProgressView("분석 구간 준비 중").controlSize(.small) }
            if let failure {
                Text(failure).font(.callout).foregroundStyle(.red)
            }
            if let stats = result.stats {
                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 5) {
                    GridRow {
                        Text("샘플"); Text("평균"); Text("최소"); Text("최대"); Text("표준편차")
                    }.font(.caption).foregroundStyle(.secondary)
                    GridRow {
                        Text("\(stats.count)")
                        Text(stats.mean, format: .number.precision(.fractionLength(3)))
                        Text(stats.min, format: .number.precision(.fractionLength(3)))
                        Text(stats.max, format: .number.precision(.fractionLength(3)))
                        Text(stats.deviation, format: .number.precision(.fractionLength(3)))
                    }.font(.system(.body, design: .monospaced))
                }
                if !other.isEmpty {
                    Text(result.correlation.map { String(format: "피어슨 상관계수 · %.3f", $0) } ?? "상관계수 계산에 충분한 데이터가 없습니다.")
                        .font(.callout)
                }
                Text("전력 스펙트럼 밀도 · Welch / Hann").font(.headline)
                if result.spectrum.isEmpty {
                    Text("연속 샘플이 부족합니다.").foregroundStyle(.secondary)
                } else {
                    spectrumChart(result.spectrum).frame(height: 125)
                }
                HStack {
                    Button("신호 CSV") { export(false) }
                    Button("스펙트럼 CSV") { export(true) }.disabled(result.spectrum.isEmpty)
                }
            } else if !loading && failure == nil {
                Text("선택 구간에 분석 가능한 샘플이 없습니다.").foregroundStyle(.secondary)
            }
            if let notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(minWidth: 490, idealWidth: 560, minHeight: 440, idealHeight: 510)
        .onAppear {
            if frozenRange == nil { frozenRange = clock.analysis }
            if path.isEmpty { path = paths.contains(initialPath) ? initialPath : (paths.first ?? "") }
        }
        .task(id: current) {
            guard !current.path.isEmpty, frozenRange != nil else { return }
            loading = true
            failure = nil
            notice = nil
            result = AnalysisResult()
            let range = current.start...current.end
            do {
                // Playback may replace the live snapshot as segments advance. Keep the
                // prepared interval for all analyses within this sheet.
                if preparedPlan != current.planID {
                    prepared = nil
                    preparedPlan = current.planID
                }
                if prepared == nil, let drive {
                    let snapshot = try await drive.prepared(in: range)
                    try Task.checkCancellation()
                    guard !snapshot.pendingSignals else {
                        failure = "분석 구간의 신호 준비가 완료되지 않았습니다."
                        loading = false
                        return
                    }
                    prepared = snapshot
                }
                let snapshot = prepared
                let otherSnapshot = snapshot?.comparison
                let work = Task.detached(priority: .userInitiated) {
                    Self.load(current, drive: snapshot, comparisonDrive: otherSnapshot)
                }
                let value = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
                guard !Task.isCancelled else { return }
                result = value
                loading = false
            } catch {
                guard !Task.isCancelled else { return }
                failure = "분석 구간 준비 실패 · " + error.localizedDescription
                loading = false
            }
        }
    }

    private func spectrumChart(_ bins: [SpectrumPoint]) -> some View {
        Canvas { context, size in
            guard let maxPower = bins.map(\.power).max(), maxPower > 0,
                  let maxFrequency = bins.last?.frequency, maxFrequency > 0 else { return }
            let rect = CGRect(x: 36, y: 5, width: max(1, size.width - 44), height: max(1, size.height - 25))
            var grid = Path()
            for i in 0...2 {
                let y = rect.minY + rect.height * CGFloat(i) / 2
                grid.move(to: CGPoint(x: rect.minX, y: y)); grid.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
            context.stroke(grid, with: .color(.secondary.opacity(0.25)), lineWidth: 1)
            var line = Path()
            for (i, p) in bins.enumerated() {
                let point = CGPoint(x: rect.minX + rect.width * p.frequency / maxFrequency,
                                    y: rect.maxY - rect.height * p.power / maxPower)
                if i == 0 { line.move(to: point) } else { line.addLine(to: point) }
            }
            context.stroke(line, with: .color(.cyan), lineWidth: 1.5)
            context.draw(Text("0").font(.caption2).foregroundColor(.secondary), at: CGPoint(x: rect.minX, y: rect.maxY + 4), anchor: .top)
            context.draw(Text(String(format: "%.1f Hz", maxFrequency)).font(.caption2).foregroundColor(.secondary), at: CGPoint(x: rect.maxX, y: rect.maxY + 4), anchor: .topTrailing)
        }
    }
}
