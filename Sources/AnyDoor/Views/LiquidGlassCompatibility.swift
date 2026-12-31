import SwiftUI

// `AdaptiveGlassEffectContainer` lives in PluginSupport so plugin modules
// can share the panel/popover styling; the surface helpers below stay Core.

extension View {
    /// Non-interactive panel surface. Use for large container backgrounds
    /// (palettes, popovers) where the surface itself isn't tappable.
    @ViewBuilder
    func adaptivePanelSurface(cornerRadius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.thickMaterial, in: shape)
        }
    }
}
