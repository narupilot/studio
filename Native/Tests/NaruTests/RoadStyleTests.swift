import CoreGraphics
import Foundation
import Testing
@testable import Naru

struct RoadStyleTests {
    private func light(_ state:DrivingMode,torque:Double=0) -> RoadLighting {
        RoadLighting(status:[DrivingState(ns:1,mode:state,available:true)],
                     steering:[SteeringSample(ns:1,torque:torque)],now:1)
    }
    @Test func individualWidthsColorsAndConfidenceFallback() throws {
        let model=ModelSample(ns:1,lines:[:],laneProbabilities:[1,0.75,0.125,1],edgeDeviations:[0.2,0.6])
        func paint(_ i:Int,_ edge:Bool=false,_ t:Double=0,_ state:DrivingMode = .engaged) throws -> LanePaint {
            try #require(LanePaint.make(model:model,lighting:light(state,torque:t),index:i,edge:edge))
        }
        let outer=try paint(0),left=try paint(1),right=try paint(2)
        let green=SIMD3<Double>(0,255,64)
        #expect(outer.halfWidth==0.12 && outer.tint.rgb==SIMD3(repeating:255))
        #expect(try paint(3).halfWidth==0.16)
        #expect(left.halfWidth==0.12 && left.tint.alpha==178 && left.tint.rgb==green)
        #expect(right.halfWidth==0.02 && right.tint.alpha==31 && right.tint.rgb==green)
        #expect(try paint(0,true).tint.rgb==SIMD3(repeating:255))
        #expect(try paint(1,true).tint.rgb==green)
        #expect(try paint(1,false,0,.override).tint.rgb==SIMD3(repeating:255))
        #expect(try paint(1,false,-0.6).tint.rgb==green)
        #expect(try paint(2,false,-0.8).tint.rgb==green)
        let orange=try paint(1,false,-0.8).tint.rgb
        #expect(orange.x==255 && abs(orange.y-115)<0.0001 && orange.z==0)
        #expect(try paint(1,true,0.9).tint.rgb==orange)
        let mid=try paint(1,false,-0.7)
        #expect(mid.tint.rgb.x>150 && mid.tint.rgb.y==255 && mid.tint.rgb.z==0)
        #expect(LanePaint.make(model:model,lighting:light(.disengaged),index:1,edge:false)==nil)
        #expect(LanePaint.make(model:model,lighting:light(.engaged),index:2,edge:true)==nil)
        #expect(LanePaint.make(model:ModelSample(ns:1,lines:[:]),lighting:light(.engaged),index:0,edge:false)==nil)
    }

    @Test func timeBasedOverrideAndInvalidation() {
        let history=[DrivingState(ns:1,mode:.override,available:true)]+(1...20).map {
            DrivingState(ns:1+Int64($0)*50_000_000,mode:.engaged,available:true)
        }
        let hold=RoadLighting(status:history,now:250_000_001)
        #expect(hold.adjacent==SIMD3(repeating:255))
        let engaged=RoadLighting(status:history,now:1_000_000_001)
        #expect(engaged.adjacent.x<1)
        let missing=RoadLighting(status:history+[DrivingState(ns:1_001_000_000,mode:nil,available:false)],now:1_002_000_000)
        #expect(!missing.known && !missing.available)
    }

    @Test func referenceGradientAndLeadLimit() {
        // Reference RGB values independently evaluated in HLS at the source vertices.
        let palette:[SIMD3<Double>]=[.init(255,61,61),.init(255,141,61),.init(236,202,122),
            .init(242,242,242),.init(202,236,122),.init(141,255,61),.init(61,255,61)]
        for (a,expected) in zip([-3.0,-1,-0.5,0,0.5,1,3],palette) {
            let color=RoadTint.acceleration(a,fraction:0.375)
            #expect(color.rgb==expected)
            #expect(color.alpha==102)
            #expect(RoadTint.acceleration(a,fraction:0.5625).alpha==51)
            #expect(RoadTint.acceleration(a,fraction:0.75).alpha==0)
        }
        let model=ModelSample(ns:1,lines:["position0":[0,0,0,150,2,0]])
        #expect(model.pathLimit(lead:nil)==100)
        #expect(model.pathLimit(lead:.init(slot:1,track:2,distance:10,left:0,speed:1))==13)
        #expect(model.pathLimit(lead:.init(slot:1,track:2,distance:30,left:0,speed:1))==50)
        #expect(model.pathLimit(lead:.init(slot:2,track:2,distance:30,left:0,speed:1))==100)
        let path=RoadVertex.ordered([0,0,0,16,2,0,15,3,0,18,4,0],acceleration:[-1,1,2,3])
        #expect(path.count==2)
        #expect(RoadVertex.clipped(path,to:8).last==RoadVertex(8,1,0))
    }

    @Test func planBarTracksTheRoadWithoutMovingTheMeasurement() throws {
        var bar=PlanBar()
        bar.update(at:1,point:RoadVertex(10,0))
        bar.update(at:50_000_001,point:RoadVertex(15,1))
        let filtered=try #require(bar.position)
        #expect(filtered.x == 11 && abs(filtered.y-0.2)<0.000001)
        let strength=bar.strength
        bar.update(at:100_000_001,point:nil)
        #expect(bar.strength<strength && bar.position==filtered)
        bar.update(at:150_000_001,point:RoadVertex(20,4))
        #expect(bar.position == RoadVertex(20,4))
        bar.update(at:500_000_001,point:nil)
        #expect(bar.position==nil)
        let first=RadarTarget(slot:1,track:4,distance:10,left:2,speed:1)
        let second=RadarTarget(slot:2,track:5,distance:12,left:0,speed:1)
        let radar=RadarSample(ns:150,modelNS:10,targets:[first,second])
        let nearby=PlanBar.leads(ModelSample(ns:10,lines:[:]),radar:radar,e2e:false)
        #expect(nearby.0?.x==first.forward && nearby.1==nil)
        #expect(radar.targets.count==2)
    }

    @Test func plannedStopRequiresPersistenceAndNoNearbyLead() {
        let history=(0...10).map { i in
            ModelSample(ns:Int64(i)*50_000_000,lines:["position0":[0,0,0,10,0,0,20,0,0]],velocities:[5,3,0])
        }
        #expect(PlannedStop.distance(history:history){_ in nil} != nil)
        #expect(PlannedStop.distance(history:[history[0]]){_ in nil} == nil)
        #expect(PlannedStop.distance(history:history){_ in 22} == nil)
    }

    @Test func originalPredictionsAreNotAssignedBySlotAlone() throws {
        let prediction=LeadPrediction(slot:0,probability:0.9,offset:0,
            points:[.init(20,1,0),.init(48,1.2,2)],accelerations:[-1,-0.5])
        let model=ModelSample(ns:50,lines:[:],leads:[prediction])
        let lead=RadarTarget(slot:1,track:nil,distance:18.48,left:-1,speed:-3,velocity:14,acceleration:-1)
        var f=InferenceFrame(model:model,radar:.init(ns:55,modelNS:50,targets:[lead]))
        let match=try #require(f.vehicles([.primary]).first)
        #expect(!match.estimated && match.modelSlot==0)
        #expect(match.relativeAcceleration==nil)
        #expect(match.path.last?.acceleration == -0.5)
        #expect(f.vehicles([.secondary]).isEmpty)
        let nearer=RadarTarget(slot:1,track:1,distance:9,left:-1,speed:-1,velocity:2,acceleration:-5)
        f.radar=RadarSample(ns:55,modelNS:50,targets:[nearer])
        let projected=try #require(f.vehicles([.primary]).first)
        #expect(projected.estimated)
        #expect(projected.course == nil && projected.path.isEmpty)
        #expect(InferenceSettings().layers.isSuperset(of:[.modelLeads,.movement]))
        #expect(InferenceSettings().layers.isDisjoint(with:[.primary,.secondary,.traffic,.tracks,.leadBars,.projections]))
        #expect(!InferenceSettings.camera.layers.contains(.tracks))
        f.radar=RadarSample(ns:55,modelNS:49,targets:[lead])
        #expect(f.vehicles([.primary]).first?.estimated==true)
    }

    @Test func flatNeutralCarsAndMetricRibbon() throws {
        let ctx=try #require(CGContext(data:nil,width:400,height:400,bitsPerComponent:8,bytesPerRow:1600,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        let data=try #require(ctx.data).assumingMemoryBound(to:UInt8.self)
        let plane=RoadPlane(size:.init(width:400,height:400),distance:36)
        ctx.translateBy(x:0,y:400);ctx.scaleBy(x:1,y:-1)
        // Disable raster edge blending for this two-ink assertion. Normal
        // display rendering anti-aliases every curved boundary.
        ctx.setShouldAntialias(false)
        var brightness=[UInt8]()
        for slot in [1,2,0] {
            ctx.clear(.init(x:0,y:0,width:400,height:400))
            VehicleGlyph(.init(slot:slot,track:nil,distance:16.48,left:0,speed:0),plane:plane).draw(ctx)
            let center=data[(200*400+200)*4]
            let window=data[(193*400+200)*4]
            #expect(center>window && Int(center)-Int(window)<50)
            brightness.append(center)
            for y in 178...222 {
                for x in 187...213 {
                    let p=4*(y*400+x)
                    if data[p+3]==255 {
                        #expect(data[p]==data[p+1] && data[p+1]==data[p+2])
                        #expect(data[p]==center || data[p]==window)
                    }
                }
            }
        }
        #expect(brightness[0]>brightness[1] && brightness[1]>brightness[2])
        ctx.clear(.init(x:0,y:0,width:400,height:400))
        ctx.setShouldAntialias(true)
        let brush=RoadBrush(ctx:ctx,plane:plane)
        brush.ribbon([RoadVertex(0,0,-2),RoadVertex(36,0,2)],limit:36,longitudinal:true,visibility:1)
        // 1.8 m over a 36 m / 400 pt plane is exactly 20 pixels.
        let painted=(0..<400).filter{data[4*(360*400+$0)+3]>0}
        #expect(painted==Array(190..<210))
    }
}
