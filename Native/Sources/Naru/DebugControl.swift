import SwiftUI

#if DEBUG
import AppKit

/// A non-interactive marker behind a SwiftUI control. The review driver uses
/// its current window coordinates, and AppKit delivers the click normally.
private final class ReviewControlView: NSView {
    var controlID = ""
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct ReviewControlAnchor: NSViewRepresentable {
    let id: String
    func makeNSView(context: Context) -> ReviewControlView {
        let view = ReviewControlView()
        view.controlID = id
        return view
    }
    func updateNSView(_ view: ReviewControlView, context: Context) { view.controlID = id }
}

@MainActor enum ReviewControls {
    private static func anchor(_ id:String,in root:NSView) -> ReviewControlView? {
        func find(_ view: NSView) -> ReviewControlView? {
            guard !view.isHiddenOrHasHiddenAncestor else { return nil }
            if let anchor = view as? ReviewControlView, anchor.controlID == id,
               !anchor.visibleRect.isEmpty, anchor.bounds.width > 0, anchor.bounds.height > 0 {
                return anchor
            }
            for child in view.subviews { if let match = find(child) { return match } }
            return nil
        }
        return find(root)
    }
    static func window(containing id:String) -> NSWindow? {
        NSApp.windows.first { window in
            guard window.isVisible,let root=window.contentView else {return false}
            return anchor(id,in:root)?.window === window
        }
    }
    static func click(_ id:String, input:String? = nil, at location:((CGSize)->CGPoint?)? = nil) -> Bool {
        for window in NSApp.windows where window.isVisible {
            guard let root = window.contentView, let anchor = anchor(id,in:root), anchor.window === window else { continue }
            let visible = anchor.visibleRect.intersection(anchor.bounds)
            guard !visible.isNull, !visible.isEmpty else { continue }
            let x = id.hasPrefix("inference.") ? visible.minX+min(8,visible.width/2) : visible.midX
            var local=NSPoint(x:x,y:visible.midY)
            if let location {
                guard let p=location(anchor.bounds.size) else {continue}
                local=NSPoint(x:p.x,y:anchor.isFlipped ? p.y:anchor.bounds.height-p.y)
                guard visible.contains(local) else {continue}
            }
            let point = anchor.convert(local, to:nil)
            guard root.bounds.contains(root.convert(point,from:nil)) else { continue }
            if let input {
                guard let editor=window.firstResponder as? NSTextView,editor.isFieldEditor else {continue}
                editor.insertText(input,replacementRange:NSRange(location:0,length:editor.string.utf16.count))
                return true
            }
            let stamp = ProcessInfo.processInfo.systemUptime
            let number = window.windowNumber
            guard number > 0,
                  let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                      timestamp: stamp, windowNumber: number, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
                  let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [],
                      timestamp: stamp + 0.001, windowNumber: number, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)
            else { continue }
            // Events are confined to this process and this window. Queue both
            // before returning so native button tracking can consume mouse-up.
            NSApp.postEvent(down, atStart: false)
            NSApp.postEvent(up, atStart: false)
            return true
        }
        return false
    }
}
#endif

extension View {
    @ViewBuilder func reviewControl(_ id: String) -> some View {
        #if DEBUG
        if ProcessInfo.processInfo.environment["NARU_CHECK_CONTROLS"] == "1" {
            background(ReviewControlAnchor(id: id).allowsHitTesting(false))
        } else { self }
        #else
        self
        #endif
    }
}
