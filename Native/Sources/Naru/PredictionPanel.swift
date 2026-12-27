import SwiftUI

private struct ModelRequest: Equatable {
    let drive: ObjectIdentifier?
    let tick: Int
}

private struct ModelLine: Sendable {
    let kind: String
    let points: [CGPoint]
}

private func modelLines(_ model: [String: [[Double]]]) -> [ModelLine] {
    model.keys.sorted().compactMap { key in
        let points = (model[key] ?? []).compactMap { p -> CGPoint? in
            guard p.count >= 2, p[0].isFinite, p[1].isFinite else { return nil }
            return CGPoint(x: p[1], y: p[0])
        }
        return points.count >= 2 ? ModelLine(kind: key, points: points) : nil
    }
}

private struct ModelDrawing: View {
    let lines: [ModelLine]
    let distance: Double
    var body: some View {
        Canvas { ctx, size in
            let scale = size.height / distance
            for m in stride(from: 10.0, through: distance, by: 10) {
                let y = size.height - scale * m
                var line = Path()
                line.move(to: CGPoint(x: 0, y: y)); line.addLine(to: CGPoint(x: size.width, y: y))
                ctx.stroke(line, with: .color(.secondary.opacity(0.22)), lineWidth: 1)
                ctx.draw(Text("\(Int(m))").font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary),
                         at: CGPoint(x: 6, y: y + 3), anchor: .topLeading)
            }
            var clipped = ctx
            clipped.clip(to: Path(CGRect(origin: .zero, size: size)))
            for line in lines {
                var path = Path()
                for (i, p) in line.points.enumerated() {
                    let point = CGPoint(x: size.width / 2 + scale * p.x, y: size.height - scale * p.y)
                    if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                let prediction = line.kind.hasPrefix("position")
                let lane = line.kind.hasPrefix("lane")
                clipped.stroke(path, with: .color(prediction ? .accentColor : lane ? .primary : .orange),
                               style: StrokeStyle(lineWidth: prediction ? 3 : 1.2, lineJoin: .round))
            }
        }
        .overlay {
            if lines.isEmpty {
                Text("현재 시각의 모델 데이터 없음").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct PredictionPanel: View {
    let clock: RouteClock
    @State private var lines: [ModelLine] = []
    @State private var loaded: ModelRequest?
    @State private var distance = 60.0
    private var request: ModelRequest {
        let t = clock.time
        return ModelRequest(drive: clock.drive.map(ObjectIdentifier.init), tick: t.isFinite ? Int(max(0, t) * 5) : 0)
    }
    var body: some View {
        let key = request
        VStack {
            HStack {
                Text("modelV2 · m").font(.caption.monospaced())
                Spacer()
                Picker("전방", selection: $distance) {
                    ForEach([30.0, 60, 100, 150], id: \.self) { Text("\(Int($0)) m") }
                }.fixedSize()
            }
            if let loaded, loaded.drive == key.drive, abs(loaded.tick - key.tick) <= 2 {
                ModelDrawing(lines: lines, distance: distance).clipped()
            } else {
                ContentUnavailableView("모델 데이터 없음", systemImage: "waveform.path")
            }
            HStack {
                Text("예측 경로").foregroundStyle(Color.accentColor)
                Text("차선")
                Text("도로 경계").foregroundStyle(.orange)
            }.font(.caption)
        }.padding(8)
        .task(id: key) {
            guard let drive = clock.drive else { lines = []; loaded = nil; return }
            let time = clock.time
            let worker = Task.detached(priority: .userInitiated) {
                modelLines(drive.model(at: time))
            }
            let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            lines = result; loaded = key
        }
    }
}
