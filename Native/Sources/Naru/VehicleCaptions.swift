import CoreGraphics
import CoreText
import Foundation

/// Shared by the sensor image and the metric plane. The anchor reserves
/// the visible car and its direction cue, never an area below a car.
enum VehicleCaptionLayout {
    struct Item {
        let target:CGRect
        let size:CGSize
        var ideal:CGRect {
            CGRect(x:target.midX-size.width/2,y:target.minY-6-size.height,width:size.width,height:size.height)
        }
    }

    /// At the horizon several cars can be closer together than their
    /// labels. Fan those labels out on a common baseline in left-to-right
    /// vehicle order, with a clear line from each caption to its own car.
    static func frames(_ items:[Item], in area:CGRect, avoiding occupied:[CGRect]) -> [CGRect?] {
        var result=[CGRect?](repeating:nil,count:items.count)
        var taken=occupied
        let room=area.insetBy(dx:2,dy:2)
        for i in items.indices where result[i]==nil {
            var group=[i]
            var j=0
            while j<group.count {
                let near=items[group[j]].ideal.insetBy(dx:-4,dy:0)
                for k in items.indices where k>i && result[k]==nil && !group.contains(k) {
                    if near.intersects(items[k].ideal) {group.append(k)}
                }
                j+=1
            }
            if group.count>1 {
                group.sort {
                    let a=items[$0].target.midX,b=items[$1].target.midX
                    return a==b ? $0<$1 : a<b
                }
                if let boxes=row(group.map{items[$0]},in:room),
                   boxes.allSatisfy({box in !taken.contains{$0.intersects(box)}}) {
                    for (index,box) in zip(group,boxes) {
                        result[index]=box
                        taken.append(box.insetBy(dx:-1,dy:-1))
                    }
                    continue
                }
            }
            if let box=frame(size:items[i].size,above:items[i].target,in:area,avoiding:taken) {
                result[i]=box
                taken.append(box.insetBy(dx:-1,dy:-1))
            }
        }
        return result
    }

    private static func row(_ items:[Item],in room:CGRect) -> [CGRect]? {
        let gap=CGFloat(5)
        var width=CGFloat.zero,origin=CGFloat.zero
        var lefts=[CGFloat]()
        for item in items {
            lefts.append(width)
            origin+=item.ideal.minX-width
            width+=item.size.width+gap
        }
        width-=gap
        guard width<=room.width,let roof=items.map({$0.target.minY}).min(),
              let height=items.map({$0.size.height}).max(),roof-6>=room.minY+height else {return nil}
        // Least-squares shift of the compact row. It is independent of
        // track iteration order, motion history and playback direction.
        origin=max(room.minX,min(room.maxX-width,origin/CGFloat(items.count)))
        let move=items.indices.map{abs(origin+lefts[$0]-items[$0].ideal.minX)}.max() ?? 0
        guard move<=112 else {return nil}
        let baseline=max(room.minY+height,roof-6-min(30,move*0.42))
        return items.indices.map { i in
            let size=items[i].size
            return CGRect(x:origin+lefts[i],y:baseline-size.height,width:size.width,height:size.height)
        }
    }

    static func frame(size:CGSize, above target:CGRect, in area:CGRect, avoiding occupied:[CGRect]) -> CGRect? {
        let room=area.insetBy(dx:2,dy:2)
        let w=size.width,h=size.height
        guard w>0,h>0,area.width>=w+4,area.height>=h+4,
              target.midX.isFinite,target.minY.isFinite else {return nil}
        let x=min(room.maxX-w,max(room.minX,target.midX-w/2))
        // If the roof touches the upper edge keep the badge against that
        // edge, next to the vehicle. Never flip the badge underneath it.
        let y=min(room.maxY-h,max(room.minY,target.minY-6-h))
        let ideal=CGRect(x:x,y:y,width:w,height:h)
        let obstacles=occupied+[target]
        if !obstacles.contains(where:{$0.intersects(ideal)}) {return ideal}

        // Try the closest free slot on the same row or above each blocker.
        // No dependency on previous frames: a random seek, playback and
        // export must place the same captions at the same coordinates.
        var best:CGRect?
        var cost=CGFloat.infinity
        func row(_ top:CGFloat) {
            let rise=(y-top)*1.2
            guard top>=room.minY,top<=y,rise<cost else {return}
            let blockers=obstacles.filter{$0.minY<=top+h && $0.maxY>=top}
            func consider(_ left:CGFloat) {
                let displacement=abs(left-x)+rise
                guard displacement<cost,left>=room.minX,left+w<=room.maxX else {return}
                guard !blockers.contains(where:{$0.minX<=left+w && $0.maxX>=left}) else {return}
                best=CGRect(x:left,y:top,width:w,height:h)
                cost=displacement
            }
            consider(x)
            for block in blockers {
                consider(block.minX-w-3)
                consider(block.maxX+3)
            }
        }
        row(y)
        for rect in occupied {row(rect.minY-h-3)}
        return best
    }
}

/// Grid marks stay at their measured row. Vehicle telemetry is always
/// laid out in upright screen coordinates, even for a rotated glyph.
struct RoadLabels {
    let ctx: CGContext
    let area: CGRect
    private static let shadow=CGColor(gray:0,alpha:0.77)
    private static let font=CTFontCreateWithName("Menlo-Bold" as CFString,11,nil)
    private static let small=CTFontCreateWithName("Menlo" as CFString,9.5,nil)
    var occupied=[CGRect]()

    private struct Caption {
        let lines:[CTLine]
        let small:Bool
        let color:CGColor
        let size:CGSize
        var pitch:CGFloat {small ? 12:14}

        init(_ text:String,color:CGColor,small:Bool) {
            self.small=small;self.color=color
            let attrs:[NSAttributedString.Key:Any]=[
                .init(kCTFontAttributeName as String):small ? RoadLabels.small : RoadLabels.font,
                .init(kCTForegroundColorAttributeName as String):color]
            lines=text.split(separator:"\n").map {
                CTLineCreateWithAttributedString(NSAttributedString(string:String($0),attributes:attrs))
            }
            let widest=lines.map{CTLineGetTypographicBounds($0,nil,nil,nil)}.max() ?? 0
            size=CGSize(width:ceil(widest)+9,height:(small ? 15.0:18.0)+Double(lines.count-1)*(small ? 12:14))
        }
    }
    private var pending=[(label:Caption,target:CGRect)]()

    init(ctx:CGContext,area:CGRect) {
        self.ctx=ctx;self.area=area
    }

    mutating func add(_ text:String, above target:CGRect, color:CGColor, small:Bool=false) {
        pending.append((Caption(text,color:color,small:small),target))
    }

    mutating func paint() {
        guard !pending.isEmpty else {return}
        let items=pending.map{VehicleCaptionLayout.Item(target:$0.target,size:$0.label.size)}
        let frames=VehicleCaptionLayout.frames(items,in:area,avoiding:occupied)
        for (index,box) in frames.enumerated() {
            guard let box else {continue}
            let (label,target)=pending[index]
            connector(from:box,to:target,color:label.color)
        }
        for (index,box) in frames.enumerated() {
            if let box {draw(pending[index].label,in:box)}
        }
        pending.removeAll(keepingCapacity:true)
    }

    mutating func grid(_ text:String, at y:CGFloat, color:CGColor) {
        let label=Caption(text,color:color,small:true)
        let room=area.insetBy(dx:2,dy:2)
        let h=label.size.height
        let box=CGRect(x:4,y:max(room.minY,min(room.maxY-h,y-h/2)),width:label.size.width,height:h)
        guard room.contains(box),!occupied.contains(where:{$0.intersects(box)}) else {return}
        draw(label,in:box)
    }

    private func connector(from rect:CGRect, to target:CGRect, color:CGColor) {
        let side=rect.maxY>=target.minY
        let a:CGPoint,b:CGPoint
        if side {
            let left=rect.midX<target.midX
            a=CGPoint(x:left ? rect.maxX:rect.minX,y:rect.midY)
            b=CGPoint(x:left ? target.minX:target.maxX,y:min(target.maxY,max(target.minY,rect.midY)))
        } else {
            a=CGPoint(x:rect.midX,y:rect.maxY)
            b=CGPoint(x:target.midX,y:target.minY-1)
        }
        ctx.saveGState()
        defer {ctx.restoreGState()}
        let bounds=CGRect(x:min(a.x,b.x),y:min(a.y,b.y),width:abs(a.x-b.x),height:abs(a.y-b.y))
            .insetBy(dx:-1,dy:-1)
        for box in occupied where box != target && box.intersects(bounds) {
            ctx.addRect(area);ctx.addRect(box);ctx.clip(using:.evenOdd)
        }
        ctx.setLineDash(phase:0,lengths:[])
        for shadow in [true,false] {
            ctx.move(to:a);ctx.addLine(to:b)
            ctx.setLineWidth(shadow ? 2:1)
            ctx.setStrokeColor(shadow ? CGColor(gray:0,alpha:0.55):color)
            ctx.strokePath()
        }
    }

    private mutating func draw(_ label:Caption, in r:CGRect) {
        ctx.setFillColor(Self.shadow)
        ctx.addPath(CGPath(roundedRect:r,cornerWidth:3,cornerHeight:3,transform:nil)); ctx.fillPath()
        ctx.saveGState()
        ctx.translateBy(x:r.minX+4.5,y:r.minY+(label.small ? 10.5:13))
        ctx.scaleBy(x:1,y:-1);ctx.textMatrix = .identity
        for (index,line) in label.lines.enumerated() {
            ctx.textPosition=CGPoint(x:0,y:-Double(index)*label.pitch)
            CTLineDraw(line,ctx)
        }
        ctx.restoreGState()
        occupied.append(r.insetBy(dx:-1,dy:-1))
    }
}
