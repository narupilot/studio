import SwiftUI
import AppKit

/// A playhead is a compositor transform. Graphs, menus and gesture recognizers
/// have no reason to be rebuilt when only the canonical time changes.
struct Playhead: NSViewRepresentable {
    enum Style {case track, progress, graph}
    let clock: RouteClock
    let range: ClosedRange<Double>
    let style: Style

    func makeNSView(context:Context) -> Surface { Surface(clock:clock,range:range,style:style) }
    func updateNSView(_ view:Surface,context:Context) { view.setRange(range) }
    static func dismantleNSView(_ view:Surface,coordinator:()) { view.stop() }

    @MainActor final class Surface: NSView {
        private let id=UUID()
        private weak var clock:RouteClock?
        private var range:ClosedRange<Double>
        private let style:Style
        private let line=CALayer()
        private let cap=CALayer()
        override var isFlipped: Bool {true}

        init(clock: RouteClock,range:ClosedRange<Double>,style:Style) {
            self.clock=clock
            self.range=range
            self.style=style
            super.init(frame:.zero)
            wantsLayer=true
            layer?.masksToBounds=true
            layer?.addSublayer(line)
            if style == .track {
                cap.cornerRadius=3
                layer?.addSublayer(cap)
            }
            applyTint()
            clock.subscribe(id) { [weak self] t in self?.move(to:t) }
        }
        required init?(coder:NSCoder) {nil}
        func stop() {clock?.unsubscribe(id);clock=nil}
        func setRange(_ next:ClosedRange<Double>) {
            guard next != range else{return}
            range=next
            move(to:clock?.time ?? 0)
        }
        override func layout() {
            super.layout()
            move(to:clock?.time ?? 0)
        }
        override func hitTest(_ point:NSPoint) -> NSView? {nil}
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            applyTint()
        }
        private func applyTint() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let tint=style == .graph ? NSColor.labelColor : NSColor.controlAccentColor
                line.backgroundColor=tint.cgColor
                cap.backgroundColor=tint.cgColor
            }
        }
        private func move(to time:Double) {
            guard bounds.width>0,bounds.height>0 else{return}
            let axis=TimeAxis(range:range,width:bounds.width)
            let x=min(bounds.width,max(0,axis.x(time)))
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if style == .progress {
                line.frame=CGRect(x:0,y:0,width:x,height:bounds.height)
            } else {
                let hidden = !range.contains(time)
                line.isHidden=hidden
                cap.isHidden=hidden
                let width:CGFloat=style == .track ? 1.5:1
                line.frame=CGRect(x:min(x,bounds.width-width),y:0,width:width,height:bounds.height)
                if style == .track {cap.frame=CGRect(x:x-2.5,y:0,width:6,height:6)}
            }
            CATransaction.commit()
        }
    }
}
