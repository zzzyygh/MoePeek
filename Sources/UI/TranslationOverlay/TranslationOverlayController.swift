import AppKit
import Defaults
import SwiftUI

/// Floating panel that shows a screenshot with translations painted over the original text.
final class TranslationOverlayPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless],
            backing: .buffered,
            defer: true
        )

        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { true }
}

/// Content view: the translated screenshot plus a status strip.
///
/// Pinned over the captured region, it carries no chrome and the status floats over the bottom
/// edge, so the window covers exactly the pixels the shot came from.
private struct TranslationOverlayContentView: View {
    let image: NSImage
    var isLoading: Bool
    var statusText: String?
    var pinned: Bool

    var body: some View {
        ZStack(alignment: .bottom) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: pinned ? .fill : .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if isLoading {
                ProgressView()
                    .controlSize(.large)
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
            }

            if let statusText, !statusText.isEmpty {
                HStack(spacing: 6) {
                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(statusText)
                        .foregroundStyle(pinned ? AnyShapeStyle(.white.opacity(0.9)) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, pinned ? 3 : 6)
                .font(pinned ? .caption2 : .callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(pinned ? AnyShapeStyle(.black.opacity(0.35)) : AnyShapeStyle(.bar))
                .allowsHitTesting(false)
            }
        }
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: pinned ? 0 : 12))
        .overlay {
            if !pinned {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(.separator, lineWidth: 1)
            }
        }
    }
}

/// Manages the in-place screenshot translation overlay lifecycle.
@MainActor
final class TranslationOverlayController {
    var onDismiss: (() -> Void)?

    private var panel: TranslationOverlayPanel?
    private var hostView: NSHostingView<TranslationOverlayContentView>?
    private var dismissMonitor: PopupDismissMonitor?
    private var currentImage: NSImage?
    private var isLoading = false
    private var statusText: String?
    /// Window origin is fixed on first show so streaming paints never jump the panel.
    private var hasPlacedFrame = false
    /// The screen rectangle the shot came from; when set, the window covers exactly that rectangle.
    private var placement: CGRect?

    /// Tells the controller where the capture came from, so the overlay covers the original text.
    func setPlacement(_ rect: CGRect) {
        placement = rect.width > 4 && rect.height > 4 ? rect : nil
    }

    func showOriginal(image: CGImage, statusText: String?) {
        let nsImage = NSImage(cgImage: image, size: pixelSize(for: image))
        currentImage = nsImage
        isLoading = true
        self.statusText = statusText
        render()
    }

    func showTranslated(image: CGImage, statusText: String?) {
        let nsImage = NSImage(cgImage: image, size: pixelSize(for: image))
        currentImage = nsImage
        isLoading = false
        self.statusText = statusText
        render()
    }

    /// Progressive paint: swap the bitmap without touching loading/status.
    func updateImage(_ image: CGImage, keepStatus: Bool) {
        let nsImage = NSImage(cgImage: image, size: pixelSize(for: image))
        currentImage = nsImage
        isLoading = false
        if !keepStatus {
            statusText = nil
        }
        render()
    }

    /// Updates the footer without touching the image. No-op before the first frame.
    ///
    /// Pinned over the capture, the strip would cover the translation below it, so it is dropped
    /// as soon as the run finishes.
    func updateStatus(_ text: String?, isComplete: Bool = false) {
        guard currentImage != nil else { return }
        if isComplete, placement != nil {
            statusText = nil
            isLoading = false
        } else {
            statusText = text
        }
        render()
    }

    func dismiss() {
        placement = nil
        dismissMonitor?.stop()
        dismissMonitor = nil
        hostView = nil
        currentImage = nil
        isLoading = false
        statusText = nil
        hasPlacedFrame = false
        panel?.contentView = nil
        panel?.close()
        panel = nil
    }

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    // MARK: - Private

    private func render() {
        guard let image = currentImage else { return }
        let contentSize = fittedContentSize(for: image)
        let isFirstShow = panel == nil
        let panel = self.panel ?? TranslationOverlayPanel(contentRect: NSRect(origin: .zero, size: contentSize))
        self.panel = panel

        let rootView = TranslationOverlayContentView(
            image: image,
            isLoading: isLoading,
            statusText: statusText,
            pinned: placement != nil
        )
        if let hostView {
            hostView.rootView = rootView
            if hostView.frame.size != contentSize {
                hostView.setFrameSize(contentSize)
            }
        } else {
            let host = NSHostingView(rootView: rootView)
            host.setFrameSize(contentSize)
            panel.contentView = host
            hostView = host
        }

        // Keep the on-screen frame stable across progressive paints.
        panel.hasShadow = placement == nil
        if let placement {
            // The window sits exactly over the captured region: no scaling, no extra chrome.
            if isFirstShow || !hasPlacedFrame || panel.frame != placement {
                panel.setFrame(placement, display: true)
                hasPlacedFrame = true
            }
        } else if isFirstShow || !hasPlacedFrame {
            panel.setContentSize(contentSize)
            place(panel, contentSize: contentSize)
            hasPlacedFrame = true
        } else if panel.frame.size != contentSize {
            // Same origin, only grow/shrink if the bitmap scale somehow changed.
            let origin = panel.frame.origin
            panel.setFrame(NSRect(origin: origin, size: contentSize), display: true)
        }

        panel.orderFrontRegardless()

        if dismissMonitor == nil {
            let monitor = PopupDismissMonitor(panel: panel) { [weak self] in
                self?.dismiss()
                self?.onDismiss?()
            }
            monitor.start()
            dismissMonitor = monitor
        }
    }

    private func fittedContentSize(for image: NSImage) -> CGSize {
        // Pinned: the window is the selection, one-to-one with the screen.
        if let placement {
            return placement.size
        }
        let imageSize = image.size
        guard imageSize.width > 0, imageSize.height > 0 else {
            return CGSize(width: 480, height: 320)
        }

        let screen = NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

        let statusHeight: CGFloat = 0
        let maxWidth = max(320, screen.width * 0.86)
        let maxHeight = max(240, screen.height * 0.82 - statusHeight)
        let scale = min(maxWidth / imageSize.width, maxHeight / imageSize.height, 1)

        var size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        size.height += statusHeight
        size.width = max(240, size.width)
        size.height = max(160, size.height)
        return size
    }

    private func place(_ panel: NSPanel, contentSize: CGSize) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        else { return }

        let visible = screen.visibleFrame
        let cursor = NSEvent.mouseLocation
        var origin = NSPoint(
            x: cursor.x - contentSize.width / 2,
            y: cursor.y - contentSize.height / 2
        )
        origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - contentSize.width - 8)
        origin.y = min(max(origin.y, visible.minY + 8), visible.maxY - contentSize.height - 8)
        panel.setFrame(NSRect(origin: origin, size: contentSize), display: true)
    }

    private func pixelSize(for image: CGImage) -> NSSize {
        // Pinned: the window is the selection, so the bitmap occupies exactly its rectangle.
        if let placement {
            return placement.size
        }
        // Backing pixels → points so Retina captures are not shown at 2× logical size.
        let scale = max(NSScreen.main?.backingScaleFactor ?? 2, 1)
        return NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
    }
}
