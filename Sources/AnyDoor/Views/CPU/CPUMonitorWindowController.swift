import AppKit
import Carbon.HIToolbox
import Observation
import PluginInterface
import PluginSupport
import SwiftUI

@MainActor
@Observable
final class CPUMonitorWindowState {
    var isPinned: Bool = false
}

@MainActor
final class CPUMonitorWindowController: NSWindowController, NSWindowDelegate {
    static let shared = CPUMonitorWindowController()

    private static let defaultSize = NSSize(width: 480, height: 640)
    private static let minSize = NSSize(width: 452, height: 560)
    private static let windowFrameKey = "cpuMonitor.windowFrame"
    private static let monitoringConsumer = "window"

    private let state = CPUMonitorWindowState()
    private var keyMonitor: Any?

    var isPinned: Bool {
        state.isPinned
    }

    private init() {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.hidesOnDeactivate = false
        window.minSize = Self.minSize
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        super.init(window: window)
        window.delegate = self
        installTitlebarPinAccessory()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func toggle() {
        if window?.isVisible == true && window?.isMiniaturized == false {
            close()
        } else {
            show()
        }
    }

    func show() {
        guard let window else { return }
        window.title = L(.builtinCPUControl)
        let wasVisible = window.isVisible
        mountContentIfNeeded()
        if !wasVisible {
            restoreFrame()
        }
        applyWindowLevel()
        CPUControlStore.shared.startMonitoring(consumer: Self.monitoringConsumer)
        installKeyMonitor()
        RegularWindowCoordinator.shared.track(window)
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
    }

    override func close() {
        window?.close()
    }

    func setPinned(_ pinned: Bool) {
        guard state.isPinned != pinned else { return }
        state.isPinned = pinned
        applyWindowLevel()
    }

    func togglePinned() {
        setPinned(!state.isPinned)
    }

    private func installTitlebarPinAccessory() {
        guard let window else { return }
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .trailing

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 34, height: 28))
        let pinHost = NSHostingView(
            rootView: CPUMonitorTitlebarPinView(
                state: state,
                onTogglePin: { [weak self] in self?.togglePinned() }
            )
        )
        pinHost.sizingOptions = []
        pinHost.frame = container.bounds
        pinHost.autoresizingMask = [.width, .height]
        container.addSubview(pinHost)

        accessory.view = container
        window.addTitlebarAccessoryViewController(accessory)
    }

    private func applyWindowLevel() {
        guard let window else { return }
        window.level = state.isPinned ? .floating : .normal
        window.collectionBehavior = state.isPinned
            ? [.canJoinAllSpaces, .fullScreenAuxiliary]
            : [.moveToActiveSpace, .fullScreenAuxiliary]
    }

    private func mountContentIfNeeded() {
        guard let window,
              window.contentView == nil
                || !(window.contentView is NSHostingView<CPUMonitorWindowRoot>) else {
            return
        }
        let host = NSHostingView(
            rootView: CPUMonitorWindowRoot(
                state: state,
                onClose: { [weak self] in self?.close() }
            )
        )
        host.frame = window.contentLayoutRect
        host.autoresizingMask = [.width, .height]
        window.contentView = host
    }

    private func restoreFrame() {
        guard let window else { return }
        if let saved = UserDefaults.standard.string(forKey: Self.windowFrameKey) {
            var rect = NSRectFromString(saved)
            if rect.width > 0,
               rect.height > 0,
               let screen = NSScreen.screens.first(where: { $0.visibleFrame.intersects(rect) }) {
                rect.size.width = max(rect.width, window.minSize.width)
                rect.size.height = max(rect.height, window.minSize.height)
                window.setFrame(window.constrainFrameRect(rect, to: screen), display: false)
                return
            }
        }
        window.center()
    }

    private func saveFrame() {
        guard let window, window.isVisible else { return }
        UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: Self.windowFrameKey)
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let eventWindowNumber = event.windowNumber
            let consumed = MainThreadIsolation.run {
                self?.handleKeyDown(
                    keyCode: keyCode,
                    modifiers: modifiers,
                    eventWindowNumber: eventWindowNumber
                ) ?? false
            }
            return consumed ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func handleKeyDown(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        eventWindowNumber: Int
    ) -> Bool {
        guard let window,
              window.isVisible,
              window.isKeyWindow,
              window.windowNumber == eventWindowNumber else {
            return false
        }
        if modifiers == .command, Int(keyCode) == kVK_ANSI_W {
            close()
            return true
        }
        if modifiers == .command, Int(keyCode) == kVK_ANSI_P {
            togglePinned()
            return true
        }
        return false
    }

    func windowDidMove(_ notification: Notification) {
        saveFrame()
    }

    func windowDidResize(_ notification: Notification) {
        saveFrame()
    }

    func windowWillClose(_ notification: Notification) {
        saveFrame()
        removeKeyMonitor()
        CPUControlStore.shared.stopMonitoring(consumer: Self.monitoringConsumer)
    }
}

private struct CPUMonitorTitlebarPinView: View {
    let state: CPUMonitorWindowState
    let onTogglePin: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let localization = LocalizationManager.shared
        let isPinned = state.isPinned

        HStack(spacing: 0) {
            Spacer(minLength: 0)
            Button(action: onTogglePin) {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 11, weight: isPinned ? .semibold : .medium))
                    .foregroundStyle(isPinned ? Color.white : Color.secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(
                                isPinned
                                    ? Color.accentColor
                                    : (isHovered ? Color.primary.opacity(0.08) : Color.clear)
                            )
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHoverSafe { isHovered = $0 }
            .help(L(isPinned ? .cpuWindowUnpinHelp : .cpuWindowPinHelp))
        }
        .padding(.trailing, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .environment(localization)
        .environment(\.locale, localization.effectiveLocale)
    }
}

private struct CPUMonitorWindowRoot: View {
    let state: CPUMonitorWindowState
    let onClose: () -> Void

    var body: some View {
        let localization = LocalizationManager.shared
        CPUManagerPopoverView(
            store: CPUControlStore.shared,
            presentation: .window,
            isPinned: state.isPinned,
            onClose: onClose
        )
        .environment(localization)
        .environment(\.locale, localization.effectiveLocale)
    }
}
