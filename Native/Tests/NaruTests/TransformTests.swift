import Testing
import Foundation
@testable import Naru
@Test func pixelGeometry() {
    for backing:CGFloat in [1,2] {
        for zoom:CGFloat? in [nil,0.33,1,2.5] {
            let t=CanvasTransform(viewport:.init(width:717,height:432),backing:backing,zoom:zoom,pan:.init(width:16,height:-5))
            let p=CGPoint(x:320,y:800)
            let q=CanvasTransform.document(t.view(p),origin:t.origin,scale:t.scale)
            #expect(abs(q.x-p.x)<0.00001 && abs(q.y-p.y)<0.00001)
            #expect(t.output(p,size:.init(width:3840,height:2160)).x==640)
            if zoom==1 { #expect(abs((t.view(p).x-t.origin.x)*backing-320)<0.00001) }
        }
    }
}
