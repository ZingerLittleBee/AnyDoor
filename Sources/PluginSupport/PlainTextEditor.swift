import SwiftUI
import AppKit

/// An `NSTextView`-backed plain-text editor whose layout is identical whether or
/// not it is editable, so toggling edit mode never shifts the text (a plain
/// SwiftUI `Text` and `TextEditor` use different insets and visibly jump).
/// Monospaced, selectable, and scrollable; read-only when `isEditable` is false.
public struct PlainTextEditor: NSViewRepresentable {
    @Binding var text: String
    var isEditable: Bool
    var focusRequestID: UUID?

    public init(text: Binding<String>, isEditable: Bool, focusRequestID: UUID? = nil) {
        self._text = text
        self.isEditable = isEditable
        self.focusRequestID = focusRequestID
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.focusRingType = .none
        // Match the rest of the app's lists: floating, auto-hiding overlay
        // scrollers that reserve no width, instead of the system's persistent
        // legacy scrollbar when "Show scroll bars" is set to "Always".
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.verticalScroller?.scrollerStyle = .overlay
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.delegate = context.coordinator
        context.coordinator.textView = textView
        textView.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.string = text
        textView.isEditable = isEditable
        applyFocusIfNeeded(to: textView, coordinator: context.coordinator)
        return scroll
    }

    public func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView else { return }
        if textView.string != text {
            textView.string = text
        }
        textView.isEditable = isEditable
        applyFocusIfNeeded(to: textView, coordinator: context.coordinator)
    }

    private func applyFocusIfNeeded(to textView: NSTextView, coordinator: Coordinator) {
        guard isEditable, let focusRequestID else {
            coordinator.lastFocusRequestID = nil
            return
        }
        guard coordinator.lastFocusRequestID != focusRequestID else { return }
        coordinator.lastFocusRequestID = focusRequestID
        Task { @MainActor [weak coordinator, weak textView] in
            guard let coordinator,
                  let textView,
                  coordinator.lastFocusRequestID == focusRequestID,
                  textView.isEditable else { return }
            if let window = textView.window {
                window.makeFirstResponder(textView)
            } else {
                coordinator.lastFocusRequestID = nil
            }
        }
    }

    public func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    @MainActor
    public final class Coordinator: NSObject, NSTextViewDelegate {
        private let text: Binding<String>
        weak var textView: NSTextView?
        var lastFocusRequestID: UUID?
        init(text: Binding<String>) { self.text = text }

        // AppKit invokes delegate callbacks on the main thread; hop into the
        // MainActor context and read from the retained text view (not the
        // non-Sendable notification) to write back the SwiftUI binding.
        public nonisolated func textDidChange(_ notification: Notification) {
            MainThreadIsolation.run {
                guard let textView else { return }
                text.wrappedValue = textView.string
            }
        }
    }
}
