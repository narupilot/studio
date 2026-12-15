import AppKit

// Studio keeps the official ferry and adds a play sail and signal trace.
let output = URL(fileURLWithPath:CommandLine.arguments[1])
let artwork = try Data(contentsOf: URL(fileURLWithPath:"Studio.svg"))
guard let image = NSImage(data:artwork), image.isValid, image.size.width == image.size.height else {
    fatalError("Invalid Studio.svg")
}
for size in [16,32,128,256,512] {
    for scale in [1,2] {
        let width=size*scale
        let rep=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:width,pixelsHigh:width,bitsPerSample:8,
            samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:32)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current=NSGraphicsContext(bitmapImageRep:rep)!
        let edge=CGFloat(width)
        let inset=(edge*0.08789).rounded()
        let rect=CGRect(x:inset,y:inset,width:edge-2*inset,height:edge-2*inset)
        let radius=rect.width*0.225
        NSBezierPath(roundedRect:rect,xRadius:radius,yRadius:radius).addClip()
        image.draw(in:rect,from:.zero,operation:.copy,fraction:1,respectFlipped:false,hints:[.interpolation:NSImageInterpolation.high])
        NSGraphicsContext.restoreGraphicsState()
        let name="icon_\(size)x\(size)"+(scale==2 ? "@2x":"")+".png"
        try rep.representation(using:.png,properties:[:])!.write(to:output.appendingPathComponent(name))
    }
}
