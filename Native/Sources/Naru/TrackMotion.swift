import Foundation

/// Host speed and calibrated angular velocity at a log publication, positive
/// yaw to the right. An invalid observation breaks the integration window.
struct EgoTurn: Sendable {
    let ns: Int64
    let velocity, yaw: Double

    /// Work backwards from the newest radar observation. Each earlier point
    /// needs to be expressed in that same, non-rotating coordinate system.
    /// A turn by the observing car is not a lane change by the target.
    static func align(_ frames: [RadarSample], using turns: [EgoTurn]) -> [RadarPose] {
        guard var now=frames.first?.ns,var i=turns.indices.last else {return []}
        var pose=RadarPose()
        var poses=[RadarPose]()
        for frame in frames {
            guard frame.ns >= 0, frame.ns <= now else {break}
            while i>0 && turns[i].ns>now {i-=1}
            repeat {
                let turn=turns[i]
                guard turn.ns>=0, turn.ns<=now, now-turn.ns<=100_000_000,
                      abs(turn.yaw)<=1, (0...70).contains(turn.velocity) else {return poses}
                let previous=max(turn.ns,frame.ns)
                let dt=Double(now-previous)*1e-9
                let angle=turn.yaw*dt
                pose.right -= sin(pose.yaw-angle*0.5)*turn.velocity*dt
                pose.yaw -= angle
                now=previous
                if now==frame.ns {break}
                guard i>0, turns[i-1].ns<turn.ns else {return poses}
                i-=1
            } while true
            if i>0 && turns[i].ns==turns[i-1].ns {break}
            poses.append(pose)
        }
        return poses
    }
}

struct RadarPose {
    var right=0.0
    var yaw=0.0
    func lateralPosition(_ target:RadarTarget) -> Double {
        right + sin(yaw)*target.forward + cos(yaw)*target.right
    }
}

/// A causal fit across one continuous radar ID. Reject the whole fit on
/// missing inputs. Fitting vRel and vEgo+vRel on the same timestamps avoids
/// attributing the observer's last instantaneous braking value to a target.
struct TrackFit {
    let slope, rms, peak: Double

    init?(_ points:[(time:Double,target:RadarTarget)], count:Int,
          sample:(Int,RadarTarget)->Double?) {
        guard count>=5,count<=points.count,points[count-1].time <= -0.45 else {return nil}
        let n=Double(count)
        let mt=points.prefix(count).reduce(0){$0+$1.time}/n
        var y=[Double]()
        y.reserveCapacity(count)
        for i in 0..<count {
            guard let value=sample(i,points[i].target),value.isFinite else {return nil}
            y.append(value)
        }
        let my=y.reduce(0,+)/n
        var xx=0.0, xy=0.0
        for i in 0..<count {
            let dt=points[i].time-mt
            xx+=dt*dt
            xy+=dt*(y[i]-my)
        }
        guard xx>1e-6 else {return nil}
        slope=xy/xx
        var residual=0.0, worst=0.0
        for i in 0..<count {
            let error=y[i]-my-slope*(points[i].time-mt)
            worst=max(worst,abs(error))
            residual+=error*error
        }
        rms=sqrt(residual/n)
        peak=worst
        guard slope.isFinite, rms.isFinite else {return nil}
    }
}
