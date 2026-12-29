import SwiftUI

/// Opened only from an overlay's controls. In the bird's-eye panel these
/// are the observations committed with the displayed bitmap. On a camera
/// require the captured frame ID, just as the compositor does.
struct LeadRecordView: View {
    let leads: [LeadPrediction]?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("모델의 선행차 예측").font(.headline)
                Spacer()
                Button("닫기") { dismiss() }.controlSize(.small).reviewControl("leads.close")
            }
            if let leads, !leads.isEmpty {
                let accepted = RecordedLead.distinct(leads)
                Text("예측 \(leads.count)개 · 구분되는 후보 위치 \(accepted.count)곳")
                let rows = Grid(alignment: .trailing, horizontalSpacing: 11, verticalSpacing: 7) {
                    GridRow {
                        Text("번호")
                        Text("시점")
                        Text("확률")
                        Text("전방 x")
                        Text("우측 y")
                        Text("위치 판정").gridColumnAlignment(.leading)
                    }.foregroundStyle(.secondary)
                    Divider()
                    ForEach(leads, id: \.slot) { lead in
                        GridRow {
                            Text("M\(lead.slot+1)")
                            Text(String(format:"+%g초",lead.offset))
                            Text(String(format:"%.1f%%",lead.probability*100))
                            coordinate(lead, \.x)
                            coordinate(lead, \.y)
                            Text(RecordedLead.reason(lead,among:accepted))
                        }
                    }
                }.monospacedDigit().font(.callout)
                if leads.count > 6 {
                    ScrollView([.horizontal, .vertical]) { rows }.frame(height: 176)
                } else { rows }
                Divider()
                Text("확률은 각 시점에 내 앞차가 될 가능성입니다. 위치는 모두 현재(t = 0)의 기기 기준 좌표입니다.")
                Text("M 번호는 예측 순서입니다. 확률이 50% 미만이거나 전방 거리만큼 불확실한 후보는 제외합니다. 위치 오차 범위가 겹치면 한 번만 그립니다.")
                    .foregroundStyle(.secondary)
            } else {
                Text(leads == nil ? "이 시점에 대응하는 모델 기록이 없습니다." : "이 기록에 선행차 예측이 없습니다.")
            }
            Text("modelV2.leadsV3").font(.caption.monospaced()).foregroundStyle(.secondary)
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
        .frame(width: 416, alignment: .leading).padding(15)
        .buttonStyle(.automatic).reviewControl("leads.detail")
    }

    private func coordinate(_ lead:LeadPrediction, _ axis:KeyPath<SIMD3<Float>,Float>) -> some View {
        let value = lead.points.first.flatMap { $0.z == 0 ? $0[keyPath:axis] : nil }
        return Text(value.map {String(format:"%.1f m",$0)} ?? "—")
    }
}

struct CameraLeadRecordView: View {
    let clock: RouteClock
    let source: String
    private var readings: [LeadPrediction]? {
        guard let drive=clock.drive, !drive.pendingSignals,
              let stamp=drive.media.nearestStamp(source,at:clock.time) else {return nil}
        return drive.modelForExposure(stamp)?.leads
    }
    var body: some View { LeadRecordView(leads:readings) }
}
