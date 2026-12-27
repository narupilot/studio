#if DEBUG
import SwiftUI

/// A reproducible vector scene. All movement is evaluated at the session's frame.
struct SyntheticCamera: View {
    let clock: RouteClock
    let source: String
    @AppStorage("nightFixture") var night = false
    var body: some View {
        let t = floor(clock.time * 20) / 20
        if let issue=clock.videoIssue {
            ZStack {Color.black; Label(issue,systemImage:"video.slash").foregroundStyle(.white)}
        } else {
        Canvas { c, size in
            guard size.width > 0, size.height > 0 else { return }
            let scale = min(size.width/960, size.height/540)
            c.translateBy(x:(size.width-960*scale)/2,y:(size.height-540*scale)/2)
            c.scaleBy(x:scale,y:scale)
            let van = 480 + 70*sin(t/5) + (source == "Wide" ? 28 : 0)
            func polygon(_ points:[CGPoint],_ color:Color) {
                var p = Path()
                p.addLines(points)
                p.closeSubpath()
                c.fill(p,with:.color(color))
            }
            let sky: [Color] = night ? [.init(red:0.02,green:0.04,blue:0.12),.indigo] :
               [.init(red:0.26,green:0.56,blue:0.79),.init(red:0.98,green:0.87,blue:0.69)]
            c.fill(Path(CGRect(x:0,y:0,width:960,height:540)),with:.linearGradient(Gradient(colors:sky),startPoint:.zero,endPoint:CGPoint(x:0,y:265)))
            c.fill(Path(ellipseIn:CGRect(x:670,y:78,width:76,height:76)),with:.color(.white.opacity(0.84)))
            for layer in 0..<4 {
                let k = Double(layer)
                var pts = [CGPoint(x:0,y:540)]
                for i in 0...96 {
                    let x = Double(i)*10
                    let a = x/90 + k*8 + t/11
                    let y = 165 + 31*k + sin(a)*30 + cos(a*2.3)*14 + sin(a*6)*4
                    pts.append(CGPoint(x:x,y:y))
                }
                pts.append(CGPoint(x:960,y:540))
                polygon(pts,Color(red:0.37-k*0.082,green:0.53-k*0.079,blue:0.61-k*0.121))
            }
            let spread:Double = source == "Wide" ? 350 : 470
            func point(_ side: Double,_ z: Double)->CGPoint {
                CGPoint(x: van+(480-van)*z + side*spread*z,y:264+276*z)
            }
            func strip(_ a:Double,_ b:Double,_ z:Double,_ end:Double,_ color:Color) {
                polygon([point(a,z),point(b,z),point(b,end),point(a,end)],color)
            }
            strip(-1.03,1.03,0,1,.init(white:0.26))
            for sign in [-1.0,1.0] {
                strip(0.94*sign,0.965*sign,0,1,.white)
                for i in 0..<14 {
                    let u = (Double(i)+t*2.2).truncatingRemainder(dividingBy:14)/14
                    let z = pow(u,3)
                    strip(0.31*sign,0.331*sign,z,min(1,pow(u+0.036,3)),.white)
                    let foot = point(1.14*sign,z)
                    c.fill(Path(CGRect(x:foot.x,y:foot.y-z*95,width:8*z,height:95*z)),with:.color(.init(white:0.8)))
                }
            }
            let car = CGRect(x:van-45,y:255+6*cos(t/3),width:90,height:53)
            c.fill(Path(roundedRect:car,cornerRadius:12),with:.color(.init(white:0.84)))
            c.fill(Path(roundedRect:car.insetBy(dx:11,dy:6).divided(atDistance:18,from:.minYEdge).slice,cornerRadius:5),with:.color(.init(white:0.19)))
            for x in [car.minX+4,car.maxX-23] {
                c.fill(Path(CGRect(x:x,y:car.minY+30,width:19,height:7)),with:.color(.red))
            }
            if night { c.fill(Path(CGRect(x:0,y:0,width:960,height:540)),with:.color(.black.opacity(0.44))) }
            if source == "Driver" {
                c.fill(Path(CGRect(x:0,y:0,width:960,height:540)),with:.color(.init(white:0.16)))
                c.draw(Text(Image(systemName:"person.crop.square")).font(.system(size:220)).foregroundColor(.gray),at:CGPoint(x:480+sin(t)*30,y:260))
            }
            c.draw(Text("SYNTHETIC   /   "+source.uppercased()).font(.system(size:19,weight:.semibold,design:.monospaced)).foregroundColor(.white),at:CGPoint(x:22,y:513),anchor:.leading)
        }.aspectRatio(16/9,contentMode:.fit).accessibilityLabel("합성 "+source)
        }
    }
}
#endif
