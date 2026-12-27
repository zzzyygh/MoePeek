import AppKit
import CoreGraphics

/// Wraps the shared shot panel for the in-place translation flow.
///
/// The translated picture is shown in the same shell a capture uses: the image at its own size, a
/// text-selection layer over the translations, annotation tools, and copy/save. Progressive paints
/// swap the picture without disturbing any of it.
@MainActor
final class TranslationOverlayController {
    var onDismiss: (() -> Void)?
    var onFeedback: ((CaptureFeedback) -> Void)?

    private let panel = CapturePanelController()
    private var placement: CGRect?
    private var pendingSpans: [InPlaceTranslationRenderer.Span] = []
    private var isShown = false

    /// The screen rectangle the shot came from; the window is placed against it.
    func setPlacement(_ rect: CGRect) {
        placement = rect.width >= 4 && rect.height >= 4 ? rect : nil
    }

    /// Where each translation landed, in image pixels.
    func setSpans(_ spans: [InPlaceTranslationRenderer.Span]) {
        pendingSpans = spans
        panel.setSpans(spans)
    }

    func showOriginal(image: CGImage, statusText: String?) {
        guard let placement else { return }
        panel.onFeedback = { [weak self] feedback in self?.onFeedback?(feedback) }
        panel.onCancel = { [weak self] in self?.onDismiss?() }
        panel.present(image: image, at: placement, spans: pendingSpans, recognizes: false)
        isShown = true
    }

    /// Progressive paint: swap the bitmap, keep the toolbar, annotations and selection.
    func updateImage(_ image: CGImage, keepStatus: Bool) {
        guard isShown else { return }
        panel.updateImage(image)
    }

    /// The panel carries no status strip any more; progress is not shown there.
    func updateStatus(_ text: String?, isComplete: Bool = false) {
        // Kept for the call sites that stream progress.
    }

    func dismiss() {
        panel.dismiss()
        isShown = false
        placement = nil
        pendingSpans = []
    }

    var isVisible: Bool { panel.isVisible }
}
