import Foundation
import Testing
@testable import Naru

struct RecordedLeadTests {
    private func lead(_ slot:Int,_ x:Float=22,_ y:Float=0,_ prob:Float=0.9,_ t:Float=0) -> LeadPrediction {
        LeadPrediction(slot:slot,probability:prob,offset:Float(slot*2),
            points:[SIMD3(x,y,t),SIMD3(x+8,y+0.25,2)],accelerations:[0.5,0.25])
    }
    @Test func separateHorizonIsNotAnotherVehicle() {
        let leads=[lead(2,22.8,0.1),lead(1,22.05,0.01),lead(0,22,0)]
        #expect(RecordedLead.distinct(leads).map(\.source.slot)==[0])
        let primary=RadarTarget(slot:1,track:nil,distance:20.48,left:0,speed:-1)
        let secondary=RadarTarget(slot:2,track:nil,distance:20.55,left:-0.01,speed:-0.97)
        let frame=InferenceFrame(model:ModelSample(ns:8,lines:[:],leads:leads),
                                 radar:RadarSample(ns:10,modelNS:8,targets:[primary,secondary]))
        #expect(frame.radar?.targets.count==2 && frame.selected.count==1)
        let layers=InferenceSettings().layers.union([.primary,.secondary,.tracks])
        let selection=frame.vehicles(layers)
        #expect(selection.count==1 && selection.first?.modelSlot==0)
        #expect(frame.readouts(layers,vehicles:selection).count==1)
        #expect(frame.model?.leads.count==3)
        #expect(frame.observationSummary(layers)?.contains("레이더 트랙 없음")==true)
    }

    @Test func distinctCurrentPositionsWithoutRadarAndNoFutureBackfill() throws {
        let leads=[lead(0),lead(1,23,3.5),lead(2,36),lead(3,17,0,0.49),lead(4,63,1,0.95,1)]
        let frame=InferenceFrame(model:ModelSample(ns:8,lines:[:],leads:leads))
        let layers:Set<InferenceLayer>=[.modelLeads,.relativeAcceleration,.labels]
        let list=frame.readouts(layers,vehicles:frame.vehicles(layers))
        #expect(list.map(\.forward)==[22,23,36])
        #expect(list.map(\.right)==[0,3.5,0])
        #expect(list.map(\.model?.slot)==[0,1,2])
        #expect(list[0].role == -1 && list[1].role == -2)
        #expect(list[1].label.contains("M2? +2s") && list[1].label.contains("23.0 m"))
        #expect(list.allSatisfy{!$0.label.contains("Δa")})
        #expect(list.first?.course != nil)
        #expect(frame.readouts([.primary,.traffic],vehicles:[]).isEmpty)
        #expect(InferenceFrame().readouts(layers,vehicles:[]).isEmpty)
        // One sample can locate a proposal but cannot establish its course.
        let stationary=LeadPrediction(slot:0,probability:0.9,offset:0,points:[SIMD3(22,0,0)],accelerations:[0.5])
        let sample=try #require(RecordedLead(stationary))
        let note=VehicleReadout(sample,layers:layers,ego:EgoMotion(ns:9,velocity:5,acceleration:2,braking:false))
        #expect(note.course==nil && note.label.hasSuffix("\nΔa -1.5 m/s²"))
    }

    @Test func reportedUncertaintyAndRadarIdentityTakePriority() {
        var a=lead(0),b=lead(1,25)
        a.initialDeviation=SIMD2(2,0.5);b.initialDeviation=SIMD2(3,0.5)
        #expect(RecordedLead.distinct([a,b]).count==1)
        var poor=lead(2,25)
        poor.initialDeviation=SIMD2(59_874,0.2)
        let kept=RecordedLead.distinct([a,b,poor])
        #expect(kept.count==1 && RecordedLead.reason(poor,among:kept)=="위치 불확실")
        #expect(RecordedLead.reason(b,among:kept)=="M1과 겹침")
        #expect(RecordedLead.reason(a,among:kept)=="후보")
        #expect(RecordedLead.reason(lead(0,4,0,0.1),among:kept)=="50% 미만")
        let one=RadarTarget(slot:1,track:81,distance:20,left:0,speed:1)
        let two=RadarTarget(slot:2,track:82,distance:20,left:0,speed:1)
        #expect(!one.duplicates(two))
        var setup=InferenceSettings()
        setup.layers.showModelVehicles()
        #expect(setup.layers.contains(.modelLeads))
        #expect(setup.layers.contains(.path) && setup.layers.contains(.lanes))
        #expect(setup.layers.isDisjoint(with:[.leadBars,.primary,.secondary,.traffic,.tracks,.projections]))
        var camera=CameraOverlay(enabled:true)
        camera.layers.showModelVehicles()
        #expect(camera.layers.isSubset(of:CameraOverlay.choices))
        #expect(camera.layers.contains(.modelLeads) && !camera.layers.contains(.leadBars))
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["NARU_PUBLIC_REPLAY"]=="1"))
    func publicModelCandidatesUseOnlyRecordedLeadArray() async throws {
        let plan=RoutePlan(try RoadProjectionTests.replayFiles())
        let drive=try await plan.snapshot(at:74.45798,demand:.init(model:true))
        let stamp=try #require(drive.media.nearestStamp("Road",at:74.45798))
        let frame=drive.inference(at:stamp.t,camera:stamp)
        // This replay contains radar returns. Plain model access must
        // neither run motion estimation nor select radar-derived icons.
        #expect(frame.tracks?.targets.isEmpty == false)
        #expect(frame.traffic.isEmpty && frame.leadMotion.isEmpty)
        #expect(frame.vehicles(InferenceSettings().layers).isEmpty)
        let leads=try #require(frame.model?.leads)
        #expect(leads.map(\.offset)==[0,2,4])
        #expect(leads.allSatisfy{$0.initialDeviation != nil})
        let candidate=try #require(frame.recordedLeads.first)
        let source=try #require(leads[candidate.source.slot].points.first)
        #expect(source.z==0 && Double(source.x)==candidate.x && Double(source.y)==candidate.y)
        var config=CameraOverlay(enabled:true,layers:[])
        config.layers.showModelVehicles()
        let head=try #require(frame.readouts(config.layers,vehicles:frame.vehicles(config.layers)).first)
        #expect(head.model?.slot==candidate.source.slot)
        #expect(head.forward==candidate.x && head.right==candidate.y)
        #expect(config.layers==[.modelLeads,.labels])
        let ink=try CameraInk.render(config,drive:drive,stamp:stamp,width:1344,height:760,mount:.zero)
        #expect(ink.image != nil && ink.modelNS==frame.model?.ns)
        let blank=try RoadScene(drive:drive,time:stamp.t,settings:.init(layers:[]),size:.init(width:600,height:500),scale:1).draw()
        let bird=try RoadScene(drive:drive,time:stamp.t,settings:.init(layers:config.layers),size:.init(width:600,height:500),scale:1).draw()
        #expect(bird.modelNS==ink.modelNS)
        let before=try #require(blank.image.dataProvider?.data) as Data
        let after=try #require(bird.image.dataProvider?.data) as Data
        let painted = before != after
        #expect(painted)
    }
}
