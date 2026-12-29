import Foundation

/// Model slots are leads at different probability horizons, not track IDs.
/// Only t[0] == 0 can be a current position. x and y are in the device
/// frame and never pass through the radar bumper offset or its sign rules.
struct RecordedLead:Sendable {
    let source:LeadPrediction
    let x,y:Double
    let deviation:SIMD2<Double>
    init?(_ prediction:LeadPrediction) {
        guard (0.5...1).contains(prediction.probability),prediction.offset.isFinite,prediction.offset>=0,
              let first=prediction.points.first,first.z==0,first.x>0,first.x<2000,abs(first.y)<2000 else {return nil}
        // A fork can report enormous deviations, e.g. several km for
        // a nearby candidate. Do not turn it into a confident vehicle,
        // or let its error ellipse swallow other usable observations.
        let sigma=prediction.initialDeviation.map{SIMD2<Double>($0)} ?? .zero
        guard sigma.x>=0,sigma.y>=0,sigma.y.isFinite,Double(first.x)>sigma.x else {return nil}
        source=prediction
        x=Double(first.x);y=Double(first.y)
        deviation=sigma
    }

    func overlaps(_ x:Double,_ y:Double,uncertainty:SIMD2<Double> = .zero) -> Bool {
        abs(self.x-x)<max(2,hypot(deviation.x,uncertainty.x)) &&
        abs(self.y-y)<max(1,hypot(deviation.y,uncertainty.y))
    }
    static func reason(_ source:LeadPrediction,among visible:[Self]) -> String {
        guard source.probability>=0.5 else {return "50% 미만"}
        guard source.points.first?.z==0 else {return "현재 값 없음"}
        guard let sample=Self(source) else {return "위치 불확실"}
        if let match=visible.first(where:{sample.overlaps($0.x,$0.y,uncertainty:$0.deviation)}),
           match.source.slot != source.slot {return "M\(match.source.slot+1)과 겹침"}
        return "후보"
    }
    static func distinct(_ predictions:[LeadPrediction]) -> [Self] {
        let values=predictions.compactMap(Self.init).sorted {
            // Prefer the present horizon to a prediction two seconds ahead.
            if $0.source.offset != $1.source.offset {return $0.source.offset<$1.source.offset}
            if $0.source.probability != $1.source.probability {return $0.source.probability>$1.source.probability}
            return $0.source.slot<$1.source.slot
        }
        var result=[Self]()
        for item in values {
            if result.contains(where:{item.overlaps($0.x,$0.y,uncertainty:$0.deviation)}) {continue}
            result.append(item)
        }
        return result
    }
}

/// A shared presentation record. A model hypothesis has no radar ID,
/// observed velocity or fabricated dRel. Its optional acceleration comes
/// from the first model sample, never from differencing display frames.
struct VehicleReadout {
    let forward,right:Double
    let role:Int // 1 primary, 2 secondary, 0 radar return, -1 present / -2 later lead probability
    let label:String
    let hasTelemetry:Bool
    let course:Double?
    let acceleration:Double?
    var model:LeadPrediction?
    var candidate:Bool {role<=0}

    init(_ path:VehiclePath,layers:Set<InferenceLayer>) {
        let target=path.target
        forward=target.forward;right=target.right;role=target.slot
        let badge=role==1 ? "P":role==2 ? "2":"R?"
        let rows=path.caption(layers)
        hasTelemetry = !rows.isEmpty
        label=rows.isEmpty ? badge:badge+" "+rows.joined(separator:"\n")
        course=path.course;acceleration=path.acceleration
    }

    init(_ lead:RecordedLead,layers:Set<InferenceLayer>,ego:EgoMotion?) {
        let prediction=lead.source
        model=prediction;role = prediction.offset==0 ? -1 : -2
        forward=lead.x;right=lead.y
        let vertices=prediction.vertices
        acceleration=vertices.first?.acceleration
        if vertices.count>=2 {
            let dx=vertices[1].x-forward,dy=vertices[1].y-right
            course=dx>=0.25 && abs(dy)<=dx ? atan2(dy,dx):nil
        } else {course=nil}
        var caption="M\(prediction.slot+1)?"
        if layers.contains(.labels) {
            if prediction.offset>0 {caption+=String(format:" +%gs",prediction.offset)}
            caption+=String(format:" %.0f%% · x %.1f m",prediction.probability*100,forward)
        }
        if layers.contains(.relativeAcceleration),let a=acceleration,let ego,ego.acceleration.isFinite {
            let delta=a-ego.acceleration
            caption+=String(format:"\nΔa %+.1f m/s²",abs(delta)<0.05 ? 0:delta)
        }
        label=caption
        hasTelemetry=true // Never remove the model provenance from a candidate.
    }
}

extension InferenceFrame {
    var recordedLeads:[RecordedLead] {RecordedLead.distinct(model?.leads ?? [])}
    func observationSummary(_ layers:Set<InferenceLayer>) -> String? {
        guard !layers.isDisjoint(with:[.primary,.secondary,.modelLeads,.traffic,.tracks,.predictions]) else {return nil}
        var line=[String]()
        if layers.contains(.modelLeads) || layers.contains(.predictions) {
            if let model {
                line.append(model.leads.isEmpty ? "모델 후보 기록 없음":"모델 예측 \(model.leads.count)개 · 후보 위치 \(recordedLeads.count)곳")
            } else {line.append("모델 기록 없음")}
        }
        if layers.contains(.traffic) || layers.contains(.tracks) {
            if let tracks,!tracks.targets.isEmpty {line.append("레이더 반사점 \(tracks.targets.count)개")}
            else {line.append("레이더 트랙 없음")}
        }
        return line.isEmpty ? nil:line.joined(separator:" · ")
    }
    func readouts(_ layers:Set<InferenceLayer>,vehicles:[VehiclePath]) -> [VehicleReadout] {
        var result=vehicles.map{VehicleReadout($0,layers:layers)}
        if layers.contains(.modelLeads) {
            for lead in recordedLeads {
                if vehicles.contains(where:{lead.overlaps($0.target.forward,$0.target.right)}) {continue}
                result.append(VehicleReadout(lead,layers:layers,ego:modelEgo))
            }
        }
        return result
    }
}

extension Set where Element == InferenceLayer {
    /// Only the vehicle layers change. Lane, road and view settings survive.
    mutating func showModelVehicles() {
        subtract([.leadBars,.primary,.secondary,.traffic,.tracks,.projections,.predictions])
        formUnion([.modelLeads,.labels])
    }
}
