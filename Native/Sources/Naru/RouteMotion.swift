import Foundation
import simd

enum PositionSource:Int,Sendable {
    case internalReceiver, external, geodeticFilter
}

struct PositionReading: Sendable {
    let ns:Int64
    let source:PositionSource
    let lat,lon:Double

    /// Keep simultaneous receivers from drawing a zigzag between antennas.
    /// A rejected fix breaks only its own stream. Lower-priority sources can
    /// supply real observations during an outage, never a synthesized bridge.
    static func route(_ readings:[Self],origin:Int64) -> [GPSPoint] {
        guard !readings.isEmpty else {return []}
        let sorted=readings.sorted {$0.ns < $1.ns}
        var preferred=[GPSPoint]()
        for source in [PositionSource.external,.internalReceiver,.geodeticFilter] {
            var interrupted=false, points=[GPSPoint]()
            var index=0, previous:Int64?
            for item in sorted where item.source==source {
                guard item.ns>0,abs(item.lat)<=90,abs(item.lon)<=180,item.lat != 0 || item.lon != 0 else {
                    interrupted=true;continue
                }
                let t=Double(item.ns-origin)*1e-9
                guard previous != item.ns else {continue}
                previous=item.ns
                while index<preferred.count && preferred[index].t<t-1 {index+=1}
                guard index==preferred.count || preferred[index].t>t+1 else {continue}
                points.append(GPSPoint(t:t,lat:item.lat,lon:item.lon,source:source,breakBefore:interrupted))
                interrupted=false
            }
            if !points.isEmpty {
                if interrupted {points[points.count-1].breakAfter=true}
                if preferred.isEmpty {preferred=points}
                else {preferred.append(contentsOf:points);preferred.sort{$0.t<$1.t}}
            }
        }
        return preferred
    }
}

/// A horizontal velocity expressed in the device filter's local frame.
/// The frame has no trustworthy latitude, longitude or absolute bearing.
struct TravelReading: Sendable {
    let ns:Int64
    let velocity:SIMD2<Double>

    static func route(_ readings:[Self],origin:Int64) -> [TravelSample] {
        guard !readings.isEmpty else {return []}
        var output=[TravelSample]()
        var previous:TravelSample?
        var barrier=false
        func flush() {
            if let last=previous,last.t != output.last?.t {output.append(last)}
        }
        for entry in readings.sorted(by:{$0.ns<$1.ns}) where entry.ns>0 {
            let t=Double(entry.ns-origin)*1e-9
            let speed=simd_length(entry.velocity)
            guard speed<=85 else {
                flush()
                if !output.isEmpty {output[output.count-1].endsRun=true}
                previous=nil;barrier=true;continue
            }
            // Suppress drift while stationary. Integrate every valid interval
            // before reducing the stored trajectory to about five points/s.
            let v=speed<0.22 ? SIMD2<Double>.zero:entry.velocity
            var sample=TravelSample(t:t,velocity:v,offset:.zero,startsRun:barrier)
            if let p=previous {
                if let delta=p.displacement(to:sample) {
                    sample.offset=p.offset+delta
                } else {
                    flush()
                    sample.startsRun=true
                }
            }
            if previous==nil || sample.startsRun || t-(output.last?.t ?? t)>=0.19 {
                output.append(sample)
            }
            previous=sample;barrier=false
        }
        flush()
        return output
    }
}

struct TravelSample: Sendable {
    let t:Double
    let velocity:SIMD2<Double>
    var offset:SIMD2<Double>
    var startsRun=false
    var endsRun=false

    func displacement(to next:Self) -> SIMD2<Double>? {
        let dt=next.t-t
        // A jump can be a restarted pose filter. Do not integrate across it.
        guard dt>0,dt<=0.35,!endsRun,!next.startsRun,
              simd_length(next.velocity-velocity)<=max(3.5,dt*16) else {return nil}
        return (velocity+next.velocity)*(0.5*dt)
    }
}

/// A piece is small enough to keep after releasing the segment and decoder.
struct TracePiece: Sendable {
    let segment:Int
    let gps:[GPSPoint]
    let travel:[TravelSample]
    let incomplete:Bool
    init(_ slice:SegmentSlice) {
        segment=slice.id;gps=slice.gps;travel=slice.travel
        incomplete = (slice.info["incompleteSegments"] ?? "[]") != "[]"
    }

    static func fixes(_ pieces:[Self]) -> [GPSPoint] {
        var result=[GPSPoint]()
        var last:Self?
        for piece in pieces where !piece.gps.isEmpty {
            let start=result.count
            // A backward clock must not interleave different segments.
            // Keep earlier observations, then restart at the first new time.
            let end=result.last?.t ?? -.infinity
            let points=piece.gps.drop(while:{$0.t<=end})
            guard !points.isEmpty else {continue}
            result.append(contentsOf:points)
            if let last,points.startIndex != 0 || last.segment+1 != piece.segment ||
               last.incomplete || last.gps.last?.breakAfter == true {
                result[start].breakBefore=true
            }
            last=piece
        }
        return result
    }

    /// Reset the origin at every outage. Different legs cannot share an
    /// absolute translation even when the filter supplies a similar heading.
    static func legs(_ pieces:[Self]) -> [[MapSample]] {
        var output=[[MapSample]](),leg=[MapSample]()
        var origin=SIMD2<Double>.zero
        func finish() {
            defer {leg=[];origin = .zero}
            guard leg.count>=2 else {return}
            if let end=output.last?.last?.t,leg[0].t<=end {
                let fresh=leg.drop(while:{$0.t<=end})
                guard fresh.count>=2,let base=fresh.first?.point else {return}
                leg=fresh.map{MapSample(t:$0.t,point:CGPoint(x:$0.point.x-base.x,y:$0.point.y-base.y),breakBefore:false)}
            }
            output.append(leg)
        }
        var previous:Self?
        for piece in pieces where !piece.travel.isEmpty {
            if let previous {
                if previous.segment+1==piece.segment,!previous.incomplete,
                   let tail=previous.travel.last,let start=piece.travel.first,
                   let step=tail.displacement(to:start) {
                    origin += tail.offset+step
                } else {finish()}
            }
            for sample in piece.travel {
                if sample.startsRun {finish()}
                let p=origin+sample.offset
                leg.append(MapSample(t:sample.t,point:CGPoint(x:p.x,y:-p.y),breakBefore:false))
            }
            previous=piece
        }
        finish()
        return output
    }
}
