import AppKit
let path=URL(fileURLWithPath:CommandLine.arguments[1])
for size in [16,32,128,256,512] {
    for scale in [1,2] {
        let width=size*scale
        let rep=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:width,pixelsHigh:width,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:32)!
        let g=NSGraphicsContext(bitmapImageRep:rep)!
        NSGraphicsContext.current=g
        let c=g.cgContext
        c.scaleBy(x:Double(width)/1024,y:Double(width)/1024)
        let rect=CGRect(x:90,y:90,width:844,height:844)
        c.addPath(CGPath(roundedRect:rect,cornerWidth:194,cornerHeight:194,transform:nil))
        c.clip()
        let colors=[CGColor(red:0.025,green:0.08,blue:0.18,alpha:1),CGColor(red:0.05,green:0.26,blue:0.43,alpha:1)]
        c.drawLinearGradient(CGGradient(colorsSpace:CGColorSpaceCreateDeviceRGB(),colors:colors as CFArray,locations:nil)!,start:.zero,end:CGPoint(x:950,y:1024),options:[])
        c.setLineCap(.round);c.setLineJoin(.round);c.setLineWidth(85)
        c.move(to:.init(x:265,y:302));c.addLine(to:.init(x:265,y:640))
        c.addCurve(to:.init(x:640,y:481),control1:.init(x:490,y:837),control2:.init(x:640,y:691))
        c.addLine(to:.init(x:640,y:302))
        c.setStrokeColor(CGColor(gray:1,alpha:1));c.strokePath()
        c.setLineWidth(38);c.move(to:.init(x:172,y:460))
        for (x,y) in [(365,460),(422,530),(485,365),(550,460),(810,460)]{c.addLine(to:.init(x:x,y:y))}
        c.setStrokeColor(CGColor(red:0.12,green:0.94,blue:0.82,alpha:1));c.strokePath()
        NSGraphicsContext.current=nil
        let name="icon_\(size)x\(size)"+(scale==2 ? "@2x":"")+".png"
        try rep.representation(using:.png,properties:[:])!.write(to:path.appendingPathComponent(name))
    }
}
