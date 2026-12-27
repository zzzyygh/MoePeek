import AppKit
import CoreGraphics

/// Lets the user drag a rectangle over the screen, so the capture knows exactly where it came from.
///
/// `screencapture -i` returns only a file: without the region's screen rectangle the translation
/// cannot be painted back where the text was, and the result has to sit in a floating window
/// somewhere else. Drawing the selection ourselves gives us that rectangle.
@MainActor
final class RegionSelectionController {
    /// One borderless window per screen; the selection lives in whichever screen it started on.
    private var windows: [SelectionWindow] = []
    private var continuation: CheckedContinuation<CGRect?, Never>?
    private var startPoint: CGPoint?
    private var currentRect: CGRect?
    private var isFinished = false

    /// Shows the frozen desktop under a crosshair and waits for a drag.
    ///
    /// The picture is captured before this is called and drawn here, so the desktop can keep
    /// changing underneath without changing what the user is selecting.
    /// Returns a rectangle in screen coordinates (points, bottom-left origin of the global screen
    /// space), or nil when cancelled.
    func select(frozen: [ScreenCaptureOCR.FrozenScreen]) async -> CGRect? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // A new shortcut can cancel this selection before the first frame.
                guard !Task.isCancelled else {
                    continuation.resume(returning: nil)
                    return
                }
                self.continuation = continuation
                self.present(frozen: frozen)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    private func present(frozen: [ScreenCaptureOCR.FrozenScreen]) {
        isFinished = false
        startPoint = nil
        currentRect = nil

        for screen in NSScreen.screens {
            guard let snapshot = frozen.first(where: { $0.frame == screen.frame })?.image else {
                // A display whose capture failed must not accept a selection it cannot crop.
                continue
            }
            let window = SelectionWindow(screen: screen, frozen: snapshot)
            window.selectionView.onMouseDown = { [weak self] point in
                self?.startPoint = point
                self?.currentRect = CGRect(origin: point, size: .zero)
                self?.refresh()
            }
            window.selectionView.onMouseDragged = { [weak self] point in
                guard let self, let start = self.startPoint else { return }
                self.currentRect = CGRect(
                    x: min(start.x, point.x),
                    y: min(start.y, point.y),
                    width: abs(point.x - start.x),
                    height: abs(point.y - start.y)
                )
                self.refresh()
            }
            window.selectionView.onMouseUp = { [weak self] point in
                guard let self, let start = self.startPoint else { return }
                let rect = CGRect(
                    x: min(start.x, point.x),
                    y: min(start.y, point.y),
                    width: abs(point.x - start.x),
                    height: abs(point.y - start.y)
                )
                // A click without a drag is not a region.
                if rect.width < 4 || rect.height < 4 {
                    self.cancel()
                } else {
                    self.finish(rect)
                }
            }
            window.selectionView.onCancel = { [weak self] in
                self?.cancel()
            }
            windows.append(window)
            window.orderFrontRegardless()
        }

        // Take focus: an LSUIElement app is not active on its own, and without this the first
        // click only activates the window instead of starting the drag.
        NSApp.activate(ignoringOtherApps: true)
        windows.first?.makeKey()
        NSCursor.crosshair.push()
    }

    private func refresh() {
        for window in windows {
            window.selectionView.selection = currentRect
            window.selectionView.needsDisplay = true
        }
    }

    private func finish(_ rect: CGRect) {
        guard let continuation, !isFinished else { return }
        isFinished = true
        teardown()
        continuation.resume(returning: rect)
        self.continuation = nil
    }

    private func cancel() {
        guard let continuation, !isFinished else { return }
        isFinished = true
        teardown()
        continuation.resume(returning: nil)
        self.continuation = nil
    }

    private func teardown() {
        NSCursor.pop()
        for window in windows {
            window.orderOut(nil)
            window.contentView = nil
        }
        windows.removeAll()
    }
}

/// Borderless, transparent window that dims one screen and draws the drag rectangle.
private final class SelectionWindow: NSWindow {
    let selectionView: SelectionView

    init(screen: NSScreen, frozen: CGImage?) {
        let view = SelectionView(frame: CGRect(origin: .zero, size: screen.frame.size))
        view.frozen = frozen
        self.selectionView = view
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        contentView = view
        setFrame(screen.frame, display: true)
    }

    override var canBecomeKey: Bool { true }
    override var acceptsFirstResponder: Bool { true }
}

/// Dims the screen, knocks the selection out clear, and labels its size.
private final class SelectionView: NSView {
    var onMouseDown: ((CGPoint) -> Void)?
    var onMouseDragged: ((CGPoint) -> Void)?
    var onMouseUp: ((CGPoint) -> Void)?
    var onCancel: (() -> Void)?
    /// Selection in global screen coordinates; converted to this view for drawing.
    var selection: CGRect? {
        didSet { needsDisplay = true }
    }

    /// The desktop as it was when the shortcut was pressed. Drawing it means the picture cannot
    /// change while the user is choosing, which is what a screenshot is supposed to guarantee.
    var frozen: CGImage? {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    /// The click that activates the window also starts the selection, with no extra press.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func mouseDown(with event: NSEvent) {
        onMouseDown?(NSEvent.mouseLocation)
    }

    override func mouseDragged(with event: NSEvent) {
        onMouseDragged?(NSEvent.mouseLocation)
    }

    override func mouseUp(with event: NSEvent) {
        onMouseUp?(NSEvent.mouseLocation)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {   // Esc
            onCancel?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let bounds = self.bounds

        // The frozen desktop first, then a dim over it: the unselected rest reads as inactive
        // without the live screen showing through.
        if let frozen {
            context.saveGState()
            context.interpolationQuality = .high
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
            context.draw(frozen, in: CGRect(origin: .zero, size: bounds.size))
            context.restoreGState()
        }

        context.setFillColor(NSColor.black.withAlphaComponent(0.28).cgColor)
        context.fill(bounds)

        guard let selection, let window else { return }
        // Global screen rect → this window's own coordinates.
        let local = window.convertFromScreen(selection)
        let rectInView = convert(local, from: nil)
        guard rectInView.width >= 1, rectInView.height >= 1 else { return }

        // Punch the selection out of the dim, back to full brightness, then outline it.
        context.saveGState()
        context.setBlendMode(.clear)
        context.fill(rectInView)
        context.restoreGState()
        if let frozen {
            // Redraw the frozen pixels in the selection at full strength.
            context.saveGState()
            context.clip(to: rectInView)
            context.interpolationQuality = .high
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
            context.draw(frozen, in: CGRect(origin: .zero, size: bounds.size))
            context.restoreGState()
        }

        context.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
        context.setLineWidth(1.5)
        context.stroke(rectInView)

        let size = "\(Int(selection.width)) × \(Int(selection.height))"
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let text = NSAttributedString(string: size, attributes: attributes)
        let textSize = text.size()
        let labelOrigin = CGPoint(
            x: rectInView.minX,
            y: max(4, rectInView.minY - textSize.height - 8)
        )
        let background = CGRect(
            x: labelOrigin.x - 6,
            y: labelOrigin.y - 3,
            width: textSize.width + 12,
            height: textSize.height + 6
        )
        context.setFillColor(NSColor.black.withAlphaComponent(0.7).cgColor)
        let path = CGPath(roundedRect: background, cornerWidth: 4, cornerHeight: 4, transform: nil)
        context.addPath(path)
        context.fillPath()
        text.draw(at: labelOrigin)
    }
}
