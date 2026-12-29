import Foundation
import MapKit
import Testing
@testable import Naru

private actor TraceProbe {
    private(set) var values=[RouteTrace]()
    func append(_ data:RouteTrace){values.append(data)}
}

struct RouteTraceTests {
    private func piece(_ id:Int,_ samples:[TravelSample],gps:[GPSPoint]=[],truncated:Bool=false)->TracePiece {
        TracePiece(SegmentSlice(id:id,demand:.timing,origin:1,startNS:1,endNS:2,complete:true,
            info:["incompleteSegments":truncated ? "[0]":"[]"],units:[:],samples:[:],
            captures:[],gps:gps,packets:[],models:[],travel:samples))
    }
    @Test func missingFixAndReceiverSwitchBreakEvenShortLines() throws {
        func fix(_ n:Int64,_ source:PositionSource = .external,_ lat:Double=37) -> PositionReading {
            PositionReading(ns:1+n*100_000_000,source:source,lat:lat,lon:127)
        }
        let result=PositionReading.route([fix(1),fix(0),fix(2,.external,.nan),fix(3),
            fix(4,.internalReceiver),fix(20,.geodeticFilter),fix(21,.geodeticFilter,92)],origin:1)
        #expect(result.count==4 && result[2].breakBefore)
        #expect(result.last?.source == .geodeticFilter)
        let map=GPSProjection(primary:result)
        #expect(map.coverage.count==3)
        #expect(map.point(at:0.2)==nil && map.point(at:1)==nil)
        let split=TracePiece.fixes([piece(0,[],gps:Array(result.prefix(2))),piece(2,[],gps:[.init(t:0.4,lat:37,lon:127)])])
        #expect(split.last?.breakBefore==true)
        let tail=PositionReading.route([fix(0),fix(1),fix(2,.external,.nan)],origin:1)
        #expect(tail.last?.breakAfter==true)
        let next=piece(1,[],gps:[.init(t:0.3,lat:37,lon:127)])
        for previous in [piece(0,[],gps:tail),piece(0,[],gps:Array(result.prefix(2)),truncated:true)] {
            let broken=GPSProjection(primary:TracePiece.fixes([previous,next]))
            #expect(broken.coverage.count==2 && broken.point(at:0.2)==nil)
        }
    }
    @Test func nearestRecordedLocationAndGeographicFit() throws {
        let route=GPSProjection(primary:[
            .init(t:2,lat:34,lon:126),.init(t:3,lat:34,lon:126.003),
            .init(t:23,lat:34,lon:126.028,breakBefore:true),.init(t:24,lat:34,lon:126.03)])
        #expect(route.nearestFix(to:4)==3)
        #expect(route.nearestFix(to:22)==23)
        #expect(route.nearestFix(to:1)==2)
        #expect(route.nearestFix(to:32)==24)
        #expect(route.nearestFix(to:.infinity)==nil)
        #expect(route.point(at:5)==nil && route.section(5...20).isEmpty)
        let bounds=try #require(route.geographicBounds)
        #expect(bounds.height>0 && bounds.width>bounds.height*10)
        let square=try #require(route.geographicRect)
        #expect(abs(bounds.midX-square.midX)<0.00001 && abs(bounds.midY-square.midY)<0.00001)
        let local=GPSProjection(local:[MapSample(t:0,point:.zero,breakBefore:false)])
        #expect(local.geographicBounds==nil)
    }

    @Test func travelIntegratesVelocityAndSeparatesMissingMotion() throws {
        func readings(_ span:ClosedRange<Int>,_ velocity:SIMD2<Double> = .init(2,0)) -> [TravelSample] {
            TravelReading.route(span.map{TravelReading(ns:1+Int64($0)*50_000_000,velocity:velocity)},origin:1)
        }
        let first=piece(0,readings(0...9)),next=piece(1,readings(10...20))
        let continuous=TracePiece.legs([first,next])
        #expect(continuous.count==1)
        #expect(abs(try #require(continuous.first?.last).point.x-2)<1e-6)
        #expect(TracePiece.legs([first,piece(2,readings(10...20))]).count==2)
        #expect(TracePiece.legs([piece(0,readings(0...9),truncated:true),next]).count==2)
        let turn=readings(0...20,SIMD2(0,3))
        #expect(abs(try #require(TracePiece.legs([piece(0,turn)]).first?.last).point.y+3)<1e-6)
        let interrupted=TravelReading.route((0...25).map{
            TravelReading(ns:1+Int64($0)*50_000_000,velocity:SIMD2($0==12 ? .nan:2,0))
        },origin:1)
        let trace=RouteTrace([piece(0,interrupted)],read:1,total:1)
        #expect(!trace.hasGPS && trace.legs.count==2)
        #expect(trace.leg(at:0.6)?.point(at:0.6)==nil)
        #expect(trace.leg(at:0.6)?.geographicRect==nil)
        #expect(trace.leg(at:1.15)?.point(at:1.15) != nil)
    }
    @Test func receiverSilenceAndClockResetsDoNotJoinLegs() {
        let readings=[0.0,1,2,3,8,9,10,11].map{ GPSPoint(t:$0,lat:35,lon:120) }
        let map=GPSProjection(primary:readings)
        #expect(map.coverage == [0...3,8...11] && map.point(at:6)==nil)
        func samples(_ span:ClosedRange<Int>) -> [TravelSample] {
            TravelReading.route(span.map{TravelReading(ns:1+Int64($0)*100_000_000,velocity:SIMD2(2,0))},origin:1)
        }
        let a=piece(0,samples(0...30),gps:Array(readings.prefix(4)))
        let b=piece(1,samples(20...45),gps:[2.5,3.1,3.2].map{GPSPoint(t:$0,lat:35,lon:121)})
        let trace=RouteTrace([a,b],read:2,total:2)
        #expect(trace.measured.point(at:3.05)==nil)
        #expect(trace.measured.primary.map(\.t)==[0,1,2,3,3.1,3.2])
        #expect(trace.legs.count==2)
        #expect(trace.leg(at:2.8)?.point(at:2.8) != nil)
        #expect(trace.leg(at:4.1)?.point(at:4.1) != nil)
    }

    @Test func mapCoordinatesZoomPickingAndProgressShareOneTransform() throws {
        let map=GPSProjection(primary:[.init(t:0,lat:5,lon:120),.init(t:1,lat:5,lon:120.003),
                                       .init(t:2,lat:5,lon:120.004)])
        let p=try #require(map.point(at:1))
        let rect=try #require(map.geographicRect)
        let coordinate=MKMapPoint(x:rect.minX+p.x*rect.width,y:rect.minY+p.y*rect.height).coordinate
        #expect(abs(coordinate.longitude-120.003)<1e-7 && abs(coordinate.latitude-5)<1e-7)
        #expect(abs(map.progress(at:1)-0.75)<1e-5)
        let viewport=TraceViewport().magnified(3,at:.init(width:10,height:12))
        let size=CGSize(width:640,height:250)
        let tx=viewport.transform(map,size:size,follow:nil)
        let pick=map.candidates(at:p.applying(tx),transform:tx)
        #expect(pick.count==1 && abs(pick[0]-1)<1e-7)
        let follow=viewport.transform(map,size:size,follow:p)
        #expect(abs(p.applying(follow).x-size.width/2)<1e-7)
        #expect(abs(p.applying(follow).y-size.height/2)<1e-7)
        let line=GPSProjection(primary:[.init(t:0,lat:40,lon:179.999),.init(t:1,lat:40,lon:-179.999)])
        #expect(try #require(line.geographicRect).width < MKMapRect.world.width*0.001)
    }
    @Test func coverageKeepsBothSidesOfSparseBreaksAndOverlappingVisits() throws {
        var gps=(0...26000).map {GPSPoint(t:Double($0)*0.1,lat:36,lon:127+Double($0)*1.0e-6)}
        gps[12001].breakBefore=true
        let path=GPSProjection(primary:gps)
        #expect(path.coverage.count==2)
        #expect(path.point(at:1200.05)==nil)
        #expect(path.point(at:1200) != nil && path.point(at:1200.1) != nil)
        let repeated=GPSProjection(primary:[.init(t:0,lat:35,lon:120),.init(t:1,lat:35,lon:120.01),
                                            .init(t:2,lat:35,lon:120),.init(t:3,lat:35,lon:120.01)])
        let size=CGSize(width:400,height:100)
        let start=try #require(repeated.point(at:0)).applying(repeated.transform(size))
        #expect(repeated.candidates(at:start,size:size)==[0,2])
    }
    @Test(.enabled(if:ProcessInfo.processInfo.environment["NARU_PUBLIC_REPLAY"]=="1"))
    func nativeReaderMatchesPublicGPSAndEstimatedRoute() async throws {
        let files=try RoadProjectionTests.replayFiles()
        let plan=RoutePlan(files)
        let seed=try await plan.snapshot(at:74.45798,demand:.playback)
        let output=TraceProbe()
        try await TraceReader(seed:seed).scan { await output.append($0) }
        let values=await output.values
        let trace=try #require(values.last)
        #expect(values.count>=2 && trace.read==3 && trace.hasGPS)
        #expect(trace.measured.primary.count==1035)
        #expect(trace.measured.point(at:2)==nil && trace.measured.point(at:74.45798) != nil)
        #expect(trace.measured.coverage.count==1)
        let relative=try #require(trace.leg(at:74.45798))
        #expect(relative.geographicRect==nil)
        let t=try #require(relative.primary.first).t
        let end=try #require(relative.primary.last).t
        print("PUBLIC TRACE",trace.measured.primary.count,trace.legs.count,"relative leg",t,end)
        func distance(_ p:GPSProjection,_ t0:Double,_ t1:Double) throws -> Double {
            let a=try #require(p.point(at:t0)),b=try #require(p.point(at:t1))
            return hypot(a.x-b.x,a.y-b.y)*p.metresPerUnit
        }
        let measured=try distance(trace.measured,70,85)
        let local=try distance(relative,70,85)
        print("PUBLIC 15s displacement GPS",measured,"motion",local)
        #expect(measured>0 && abs(measured-local)<0.1*measured)
    }
}
