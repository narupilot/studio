import SwiftUI
import AppKit

/// Search stays next to the collection it filters, including when it is empty.
struct WorkspaceSearch: NSViewRepresentable {
    let prompt:String
    @Binding var text:String

    @MainActor final class Coordinator:NSObject,NSSearchFieldDelegate {
        var text:Binding<String>
        init(text:Binding<String>) {self.text=text}
        func controlTextDidChange(_ obj:Notification) {
            guard let field=obj.object as? NSSearchField else{return}
            text.wrappedValue=field.stringValue
        }
        @objc func commit(_ field:NSSearchField) { text.wrappedValue=field.stringValue }
    }
    func makeCoordinator()->Coordinator { Coordinator(text:$text) }
    func makeNSView(context:Context)->NSSearchField {
        let field=NSSearchField()
        field.delegate=context.coordinator
        field.target=context.coordinator
        field.action=#selector(Coordinator.commit(_:))
        field.placeholderString=prompt
        field.setAccessibilityLabel(prompt)
        field.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        field.setContentHuggingPriority(.defaultLow,for:.horizontal)
        return field
    }
    func updateNSView(_ field:NSSearchField,context:Context) {
        context.coordinator.text=$text
        if field.stringValue != text {field.stringValue=text}
    }
    @MainActor static func focus(in view:NSView?) -> Bool {
        guard let view,!view.isHidden else{return false}
        if let field=view as? NSSearchField {
            field.window?.makeFirstResponder(field)
            field.selectText(nil)
            return true
        }
        for child in view.subviews where focus(in:child) {return true}
        return false
    }
}
