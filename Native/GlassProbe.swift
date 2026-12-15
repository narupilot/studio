import SwiftUI
import AppKit
struct Probe: View {
 @Namespace var ns
 var body: some View {
  GlassEffectContainer {
   Button("A") {}.buttonStyle(.glass)
   Button("B") {}.buttonStyle(.glassProminent)
   Image(systemName:"star").glassEffect().glassEffectID("a",in:ns).glassEffectUnion(id:"b",namespace:ns)
  }
 }
 func appkit() { _ = NSGlassEffectView(); _ = NSGlassEffectContainerView() }
}
