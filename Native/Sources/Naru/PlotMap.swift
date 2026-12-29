import SwiftUI
import Foundation
import MapKit

struct MapSample: Sendable {
    let t: Double
    let point: CGPoint
    let breakBefore: Bool
}

/// Both recordings share a local, aspect-preserving projection.
struct GPSProjection: Sendable {
    let id=UUID()
    let geographicRect: MKMapRect?
    let metresPerUnit: Double
    let coverage:[ClosedRange<Double>]
    let primary: [MapSample]
    let comparison: [MapSample]
    private let lengths:[Double]
    let route: Path
    let otherRoute: Path
    let extent: CGSize
    // The drawing transform uses a square with equal horizontal and
    // vertical scale. MapKit instead needs the tight, nonzero bounds.
    var geographicBounds: MKMapRect? {
        guard let rect=geographicRect else {return nil}
        let w=rect.width*extent.width,h=rect.height*extent.height
        return MKMapRect(x:rect.midX-w/2,y:rect.midY-h/2,width:w,height:h)
    }

    func nearestFix(to t:Double) -> Double? {
        guard t.isFinite,!primary.isEmpty else {return nil}
        var lo=0,hi=primary.count
        while lo<hi {
            let m=(lo+hi)/2
            if primary[m].t<t {lo=m+1} else {hi=m}
        }
        if lo==0 {return primary.first?.t}
        if lo==primary.count {return primary.last?.t}
        return t-primary[lo-1].t<=primary[lo].t-t ? primary[lo-1].t:primary[lo].t
    }
    private static func path(_ points: [MapSample]) -> Path {
        var path = Path(), started = false
        for p in points {
            if started && !p.breakBefore { path.addLine(to: p.point) }
            else { path.move(to: p.point) }
            started = true
        }
        return path
    }
    init(_ drive: DriveData, other:DriveData?=nil) {
        self.init(primary: drive.gps, comparison: (other ?? drive.comparison)?.gps ?? [])
    }
    init(primary positions: [GPSPoint], comparison other: [GPSPoint] = []) {
        func valid(_ p:GPSPoint) -> Bool {
            p.t.isFinite && abs(p.lat)<=90 && abs(p.lon)<=180
        }
        let a=positions.filter(valid), b=other.filter(valid)
        let first=a.first ?? b.first
        let latitude=min(85.051,max(-85.051,first?.lat ?? 0))
        let reference=MKMapPoint(CLLocationCoordinate2D(latitude:latitude,longitude:first?.lon ?? 0))
        let world=MKMapRect.world.width
        let polar = a.contains{abs($0.lat)>85.051} || b.contains{abs($0.lat)>85.051}
        func map(_ fix:GPSPoint) -> CGPoint {
            if polar {
                // MapKit's flat world ends at the Mercator limit. The local
                // renderer can still display high-latitude observations.
                let dx=(fix.lon-(first?.lon ?? 0)).remainder(dividingBy:360)
                return CGPoint(x:dx*cos((first?.lat ?? 0)*Double.pi/180)*111195,y:-fix.lat*111195)
            }
            let p=MKMapPoint(CLLocationCoordinate2D(latitude:fix.lat,longitude:fix.lon))
            let dx=(p.x-reference.x).remainder(dividingBy:world)
            return CGPoint(x:reference.x+dx,y:p.y)
        }
        func convert(_ gps:[GPSPoint]) -> [MapSample] {
            let sorted=gps.sorted{$0.t<$1.t}
            let steps=zip(sorted,sorted.dropFirst()).map{$1.t-$0.t}.filter{$0>0}.sorted()
            let gap=steps.count<3 ? 1.75:min(1.75,max(0.5,steps[steps.count/2]*2.5))
            var samples=[MapSample]()
            for (i,p) in sorted.enumerated() {
                if i%4096==0 && Task.isCancelled {return []}
                let split = i>0 && (p.breakBefore || sorted[i-1].breakAfter || p.source != sorted[i-1].source ||
                    p.t<=sorted[i-1].t || p.t-sorted[i-1].t>gap)
                samples.append(MapSample(t:p.t,point:map(p),breakBefore:split))
            }
            return samples
        }
        self.init(points:convert(a),other:convert(b),metresPerPoint:polar ? 1:MKMetersPerMapPointAtLatitude(latitude),
                  geographic:!polar && first != nil)
    }
    init(local points:[MapSample]) {
        self.init(points:points,other:[],metresPerPoint:1,geographic:false)
    }
    private init(points a:[MapSample],other b:[MapSample],metresPerPoint:Double,geographic:Bool) {
        var ranges=[ClosedRange<Double>]()
        if let first=a.first {
            var start=first.t, end=start
            for p in a.dropFirst() {
                if p.breakBefore {ranges.append(start...end);start=p.t}
                end=p.t
            }
            ranges.append(start...end)
        }
        coverage=ranges
        guard let first=a.first ?? b.first else {
            lengths=[];primary=[];comparison=[];route=Path();otherRoute=Path();extent = .zero
            geographicRect=nil;metresPerUnit=1
            return
        }
        var minX=first.point.x,maxX=minX,minY=first.point.y,maxY=minY
        for points in [a,b] {
            for p in points {
                minX=min(minX,p.point.x);maxX=max(maxX,p.point.x)
                minY=min(minY,p.point.y);maxY=max(maxY,p.point.y)
            }
        }
        let spanX=maxX-minX,spanY=maxY-minY
        let scale=max(24/metresPerPoint,spanX,spanY)/0.86
        metresPerUnit=scale*metresPerPoint
        let x=(minX+maxX-scale)/2,y=(minY+maxY-scale)/2
        geographicRect=geographic ? MKMapRect(x:x,y:y,width:scale,height:scale):nil
        extent=CGSize(width:max(24/metresPerPoint,spanX)/scale,height:max(24/metresPerPoint,spanY)/scale)
        func project(_ samples:[MapSample]) -> [MapSample] {
            // Retain both ends of *every* run. Even a short outage in a very
            // long route must survive display sampling and hit testing.
            let step=max(1,(samples.count+23999)/24000)
            var projected=[MapSample]()
            for (i,p) in samples.enumerated() {
                if i%4096==0 && Task.isCancelled {return []}
                if i%step != 0 && !p.breakBefore && i+1<samples.count && !samples[i+1].breakBefore {continue}
                projected.append(MapSample(t:p.t,point:CGPoint(x:(p.point.x-x)/scale,y:(p.point.y-y)/scale),
                                           breakBefore:p.breakBefore))
            }
            return projected
        }
        let pa=project(a),pb=project(b)
        primary=pa;comparison=pb
        var length=0.0,distances=[Double]()
        for (i,p) in pa.enumerated() {
            if i>0 && !p.breakBefore {
                length+=hypot(p.point.x-pa[i-1].point.x,p.point.y-pa[i-1].point.y)
            }
            distances.append(length)
        }
        lengths=distances
        route=Self.path(pa);otherRoute=Self.path(pb)
    }
    // Clip only visible strokes. These endpoints are for display, never samples.
    // A progressively growing extent changes every projected coordinate, even
    // with the same route identity and analysis range. Derive the highlight
    // from this exact snapshot, never a task cached by range alone.
    func section(_ range: ClosedRange<Double>) -> Path {
        guard let first = primary.first, let last = primary.last else { return Path() }
        if range.lowerBound <= first.t && range.upperBound >= last.t { return route }
        guard range.upperBound>first.t,range.lowerBound<last.t else {return Path()}
        var lo=0,hi=primary.count
        while lo<hi {
            let m=(lo+hi)/2
            if primary[m].t<=range.lowerBound {lo=m+1} else {hi=m}
        }
        var result = Path(), connected = false
        for i in max(lo,1)..<primary.count {
            let a=primary[i-1],b=primary[i]
            if a.t >= range.upperBound { break }
            guard b.t > range.lowerBound, b.t > a.t, !b.breakBefore else {
                connected = false
                continue
            }
            func position(_ time: Double) -> CGPoint {
                if time <= a.t { return a.point }
                if time >= b.t { return b.point }
                let f = (time - a.t) / (b.t - a.t)
                return CGPoint(x: a.point.x + f * (b.point.x - a.point.x),
                               y: a.point.y + f * (b.point.y - a.point.y))
            }
            if !connected { result.move(to: position(range.lowerBound)) }
            result.addLine(to: position(range.upperBound))
            connected = true
        }
        return result
    }
    /// Fraction of the drawn path length, never a fraction of elapsed time.
    /// Exclude missing spans from the length as well as from the geometry.
    func progress(at time: Double) -> CGFloat {
        guard let total=lengths.last,total>0 else {return 0}
        var lo=0,hi=primary.count
        while lo<hi {
            let mid=(hi+lo)/2
            if primary[mid].t<=time {lo=mid+1} else {hi=mid}
        }
        guard lo>0 else {return 0}
        guard lo<primary.count else {return 1}
        let a=primary[lo-1],b=primary[lo]
        if b.breakBefore || b.t<=a.t {return lengths[lo-1]/total}
        let f=(time-a.t)/(b.t-a.t)
        return (lengths[lo-1]+(lengths[lo]-lengths[lo-1])*f)/total
    }
    func heading(at time:Double) -> Double? {
        guard let p=point(at:time) else {return nil}
        for span in [0.4,1.0] {
            guard let range=coverage.first(where:{$0.contains(time)}) else {return nil}
            let a=point(at:max(range.lowerBound,time-span)) ?? p
            let b=point(at:min(range.upperBound,time+span)) ?? p
            if hypot(b.x-a.x,b.y-a.y)*metresPerUnit>=1 {return atan2(b.x-a.x,a.y-b.y)}
        }
        return nil
    }
    func point(at time: Double) -> CGPoint? {
        guard !primary.isEmpty else { return nil }
        var lo = 0, hi = primary.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if primary[mid].t < time { lo = mid + 1 } else { hi = mid }
        }
        if lo == 0 { return abs(time - primary[0].t) < 1e-6 ? primary[0].point : nil }
        if lo == primary.count { return abs(time - primary[lo - 1].t) < 1e-6 ? primary[lo - 1].point : nil }
        let a = primary[lo - 1], b = primary[lo]
        if abs(time - b.t) < 0.000001 { return b.point }
        guard !b.breakBefore else { return nil }
        guard b.t > a.t else { return a.point }
        let f = (time - a.t) / (b.t - a.t)
        return CGPoint(x: a.point.x + (b.point.x - a.point.x) * f, y: a.point.y + (b.point.y - a.point.y) * f)
    }
    func transform(_ size: CGSize) -> CGAffineTransform {
        let scale = min(max(1, size.width - 24) / max(0.000001, extent.width),
                        max(1, size.height - 24) / max(0.000001, extent.height))
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
            tx: size.width / 2 - scale / 2, ty: size.height / 2 - scale / 2)
    }
    func candidates(at location: CGPoint, size: CGSize) -> [Double] {
        candidates(at:location,transform:transform(size))
    }
    func candidates(at location:CGPoint, transform:CGAffineTransform) -> [Double] {
        var result: [Double] = []
        var best: (time: Double, distance: CGFloat)?
        func finish() {
            if let best { result.append(best.time) }
            best = nil
        }
        for i in primary.indices {
            let p = primary[i]
            let end = p.point.applying(transform)
            let start: CGPoint
            let startTime: Double
            if i > 0 && !p.breakBefore {
                start = primary[i - 1].point.applying(transform)
                startTime = primary[i - 1].t
            } else {
                finish(); start = end; startTime = p.t
            }
            // Two consecutive long edges may both hit the cursor but
            // meet somewhere far away. Those are distinct visits.
            if best != nil && hypot(location.x-start.x,location.y-start.y)>=15 {finish()}
            let dx = end.x - start.x, dy = end.y - start.y
            let length2 = dx * dx + dy * dy
            let f = length2 > 0 ? min(1, max(0, ((location.x - start.x) * dx + (location.y - start.y) * dy) / length2)) : 0
            let d = hypot(location.x - start.x - f * dx, location.y - start.y - f * dy)
            if d < 15 {
                if best == nil || d < best!.distance {
                    best = (startTime + Double(f) * (p.t - startTime), d)
                }
            } else { finish() }
        }
        finish()
        return result.sorted()
    }
}
