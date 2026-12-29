import Foundation
import Testing
import simd
@testable import Naru

struct TrackMotionTests {
    // Independent circular-arc truth. Construct radar coordinates in the car's
    // changing frame for a vehicle moving at (16, lateral) in the final plane.
    private func samples(lateral:Double, yaw:Double) -> ([RadarSample],[EgoTurn]) {
        var history=[RadarSample](), turns=[EgoTurn]()
        for i in 0...16 {
            let ns=Int64(1_000_000_000+i*50_000_000)
            let t=Double(i-16)/20, a=yaw*t
            let x=30+16*t-(yaw==0 ? 20*t : 20*sin(a)/yaw)
            let y=3+lateral*t-(yaw==0 ? 0 : 20*(1-cos(a))/yaw)
            let target=RadarTarget(slot:0,track:7,distance:Float(cos(a)*x+sin(a)*y-1.52),
                left:Float(sin(a)*x-cos(a)*y),speed:-4)
            history.append(RadarSample(ns:ns,modelNS:0,targets:[target]))
            turns.append(EgoTurn(ns:ns,velocity:20,yaw:yaw))
        }
        return (history,turns)
    }

    @Test func calibratedYawAndObserverTurn() throws {
        let calib=RoadCalibration(ns:1,rotation:SIMD3(0.04,0.17,-0.02),wideRotation:nil,height:1.2)
        let xyz=RoadLens.rotation(calib.rotation)*SIMD3(0,0,0.08)
        #expect(abs(DeviceSpin(ns:2,rate:xyz).yaw(calib)-0.08)<1e-8)
        for yaw in [-0.08,0.0,0.08] {
            for lateral in [-1.5,0.0,1.1] {
                let (history,turns)=samples(lateral:lateral,yaw:yaw)
                let observed=RadarTraffic(history:history,egoSpeed: { _ in 20 },excluding:[],turns:turns)
                let right=try #require(observed.others.first?.rightSpeed)
                #expect(abs(right-lateral)<0.001)
                let lead=RadarTarget(slot:2,track:7,distance:28.48,left:-3,speed:-4)
                let matched=RadarTraffic(history:history,egoSpeed: { _ in 20 },excluding:[lead],turns:turns)
                #expect(matched.others.isEmpty && matched.leadMotion[2]==right)
            }
        }
    }

    @Test func staleOrAmbiguousObservationsCantSupplyCourse() throws {
        let (history,turns)=samples(lateral:1,yaw:0.06)
        var invalid=turns
        invalid[14]=EgoTurn(ns:turns[14].ns,velocity:20,yaw:.nan)
        var duplicate=turns
        duplicate.insert(turns[13],at:13)
        for data in [[],Array(turns.dropLast(5)),invalid,duplicate] {
            let tracks=RadarTraffic(history:history,egoSpeed: { _ in 20 },excluding:[],turns:data)
            #expect(tracks.others.count==1)
            #expect(tracks.others.first?.rightSpeed==nil)
        }
        let swapped=RadarTarget(slot:1,track:7,distance:25,left:-3,speed:-4)
        #expect(RadarTraffic(history:history,egoSpeed: { _ in 20 },excluding:[swapped],turns:turns).leadMotion.isEmpty)
        let vision=RadarTarget(slot:1,track:nil,distance:28.48,left:-3,speed:-4)
        #expect(RadarTraffic(history:history,egoSpeed: { _ in 20 },excluding:[vision],turns:turns).leadMotion.isEmpty)
        let (noisy,_)=samples(lateral:6.2,yaw:0.06)
        #expect(RadarTraffic(history:noisy,egoSpeed: { _ in 20 },excluding:[],turns:turns).others.first?.rightSpeed==nil)
    }

    @Test func relativeFiguresAndWorldMotionAreIndependent() throws {
        let lead=RadarTarget(slot:1,track:7,distance:28.48,left:-3,speed:-4)
        let path=VehiclePath(target:lead,relative:1,velocity:16,acceleration:-1,rightSpeed:-2,prediction:nil)
        #expect(path.estimated && path.course == atan2(-2.0,16.0))
        #expect(path.acceleration == -1)
        let end=try #require(path.path.last)
        #expect(abs(end.x-60)<0.001 && abs(end.y+0.75)<0.001 && end.acceleration == -1)
        #expect(path.caption([.labels,.relativeAcceleration])==["28.5 m","Δa +1.0 m/s²"])
        #expect(path.caption([.labels])==["28.5 m"])
        #expect(path.caption([.relativeAcceleration])==["Δa +1.0 m/s²"])
        #expect(path.caption([]).isEmpty)
        let stop=VehiclePath(target:lead,relative:nil,velocity:5,acceleration:-5,rightSpeed:1,prediction:nil)
        #expect(try abs(#require(stop.path.last).x-32.5)<0.001)
        #expect(stop.caption([.labels,.relativeAcceleration])==["28.5 m"])
        let missing=VehiclePath(target:lead,relative:nil,velocity:10,acceleration:nil,rightSpeed:1,prediction:nil)
        #expect(missing.course != nil && missing.path.isEmpty)
        let unknown=VehiclePath(target:lead,relative:1,velocity:16,acceleration:1,rightSpeed:nil,prediction:nil)
        #expect(unknown.course==nil && unknown.path.isEmpty)
    }
}
