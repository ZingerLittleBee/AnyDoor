import AppKit
import SwiftUI

public struct PluginPalettePageContext: Sendable {
    public let popPage: @MainActor @Sendable () -> Void
    public let closePalette: @MainActor @Sendable () -> Void
    public let setPreferredSize: @MainActor @Sendable (CGSize?) -> Void

    public init(
        popPage: @escaping @MainActor @Sendable () -> Void,
        closePalette: @escaping @MainActor @Sendable () -> Void,
        setPreferredSize: @escaping @MainActor @Sendable (CGSize?) -> Void
    ) {
        self.popPage = popPage
        self.closePalette = closePalette
        self.setPreferredSize = setPreferredSize
    }
}

public struct PluginPalettePage {
    public let preferredSize: CGSize?
    public let makeContent: @MainActor (PluginPalettePageContext) -> AnyView
    public let handleKeyDown: (@MainActor (_ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags, _ characters: String?, _ isComposing: Bool) -> Bool)?
    public let onAppear: (@MainActor () async -> Void)?
    public let onDisappear: (@MainActor () -> Void)?

    public init(
        preferredSize: CGSize? = nil,
        makeContent: @escaping @MainActor (PluginPalettePageContext) -> AnyView,
        handleKeyDown: (@MainActor (_ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags, _ characters: String?, _ isComposing: Bool) -> Bool)? = nil,
        onAppear: (@MainActor () async -> Void)? = nil,
        onDisappear: (@MainActor () -> Void)? = nil
    ) {
        self.preferredSize = preferredSize
        self.makeContent = makeContent
        self.handleKeyDown = handleKeyDown
        self.onAppear = onAppear
        self.onDisappear = onDisappear
    }
}

public struct PluginPanelBadge: Equatable, Sendable {
    public enum Tone: Equatable, Sendable {
        case neutral
        case warning
        case critical
    }

    public let text: String
    public let tone: Tone

    public init(text: String, tone: Tone) {
        self.text = text
        self.tone = tone
    }
}
