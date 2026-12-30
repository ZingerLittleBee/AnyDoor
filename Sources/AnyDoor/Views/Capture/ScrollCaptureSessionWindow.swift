import AppKit
import SwiftUI

/// Floating preview + Done/Cancel for an interactive scrolling capture. The
/// preview grows and auto-scrolls to the bottom as frames are stitched. The panel
/// is non-activating so the target window keeps scroll focus; the session grabs
/// the viewport *below* this panel so it never appears in the stitched image.
@MainActor
final class ScrollCaptureSessionWindow {
    private var panel: NSPanel?
    let model = ScrollCaptureSessionModel()

    /// 0 until presented; the window number the session passes to the below-window grab.
    var windowNumber: Int { panel?.windowNumber ?? 0 }

    func present(viewport: CGRect, onDone: @escaping () -> Void, onCancel: @escaping () -> Void) {
        model.reset()
        model.onDone = onDone
        model.onCancel = onCancel
        guard panel == nil else { return }

        let size = CGSize(width: 320, height: 440)
        // Bottom-right of the viewport's display (does not matter for correctness —
        // the grab excludes this window — but keep it off the viewport visually).
        let screen = (NSScreen.screens.first { $0.frame.contains(CGPoint(x: viewport.midX, y: viewport.midY)) }
                      ?? NSScreen.main)?.visibleFrame ?? .zero
        let origin = CGPoint(x: screen.maxX - size.width - 16, y: screen.minY + 16)
        let p = NSPanel(contentRect: CGRect(origin: origin, size: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.level = .statusBar
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = NSHostingView(rootView: ScrollCaptureSessionView(model: model))
        p.orderFrontRegardless()
        panel = p
    }

    func appendPreviewSlice(
        _ image: NSImage,
        placement: ScrollStitchAccumulator.IngestPlacement,
        totalHeightPx: Int
    ) {
        let slice = ScrollPreviewSlice(image: image)
        switch placement {
        case .seed:
            model.previewSlices = [slice]
        case .appendBottom:
            model.previewSlices.append(slice)
        case .prependTop:
            model.previewSlices.insert(slice, at: 0)
        }
        model.lastPlacement = placement
        model.heightPx = totalHeightPx
    }

    func updateHeight(_ heightPx: Int) {
        model.heightPx = heightPx
    }

    func dismiss() {
        panel?.contentView = nil
        panel?.orderOut(nil)
        panel = nil
        model.reset()
    }
}

struct ScrollPreviewSlice: Identifiable {
    let id = UUID()
    let image: NSImage
}

@MainActor
@Observable
final class ScrollCaptureSessionModel {
    var previewSlices: [ScrollPreviewSlice] = []
    var heightPx: Int = 0
    var lastPlacement: ScrollStitchAccumulator.IngestPlacement = .appendBottom
    var onDone: (() -> Void)?
    var onCancel: (() -> Void)?

    func reset() {
        previewSlices.removeAll(keepingCapacity: false)
        heightPx = 0
        lastPlacement = .appendBottom
        onDone = nil
        onCancel = nil
    }
}

private struct ScrollCaptureSessionView: View {
    @Bindable var model: ScrollCaptureSessionModel

    var body: some View {
        VStack(spacing: 10) {
            Text(L(.captureScrollTitle))
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        Color.clear.frame(height: 1).id("top")
                        ForEach(model.previewSlices) { slice in
                            Image(nsImage: slice.image)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: .infinity)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .onChange(of: model.heightPx) { _, _ in
                    let target = model.lastPlacement == .prependTop ? "top" : "bottom"
                    let anchor: UnitPoint = model.lastPlacement == .prependTop ? .top : .bottom
                    withAnimation(.linear(duration: 0.1)) { proxy.scrollTo(target, anchor: anchor) }
                }
            }

            Text(L(.captureScrollCaptured, model.heightPx))
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Button(L(.captureScrollCancel)) { model.onCancel?() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(L(.captureScrollDone)) { model.onDone?() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .frame(width: 320, height: 440)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}
