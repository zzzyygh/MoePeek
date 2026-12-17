import AppKit
import CoreGraphics
import Defaults
import Foundation

/// Orchestrates Option+S for the in-place overlay path:
/// capture → group lines into paragraphs → progressive translate → paint each result in place.
@MainActor
final class ScreenshotTranslationOverlayCoordinator {
    enum Outcome: Equatable {
        case shown
        case cancelled
        case failed(message: String)
    }

    private let permissionManager: any PermissionChecking
    private let registry: TranslationProviderRegistry
    /// Only the shot: recognition is slow enough that showing the picture first matters.
    private let captureShot: @MainActor () async throws -> ScreenCaptureOCR.CapturedRegion

    init(
        permissionManager: any PermissionChecking,
        registry: TranslationProviderRegistry,
        captureShot: @escaping @MainActor () async throws -> ScreenCaptureOCR.CapturedRegion = ScreenCaptureOCR.captureRegion
    ) {
        self.permissionManager = permissionManager
        self.registry = registry
        self.captureShot = captureShot
    }

    /// - `onPlacement`: once, before the first image: where the shot came from on screen, so the
    ///   overlay can cover that exact rectangle instead of floating somewhere else.
    /// - `onOriginal`: once, raw screenshot.
    /// - `onTranslated`: repeatedly as paragraphs/stream chunks arrive (progressive replace).
    func run(
        onPlacement: @escaping @MainActor (CGRect) -> Void,
        onOriginal: @escaping @MainActor (CGImage) -> Void,
        onLayout: @escaping @MainActor ([InPlaceTranslationRenderer.Span]) -> Void,
        onTranslated: @escaping @MainActor (CGImage) -> Void,
        onStatus: @escaping @MainActor (String, Bool) -> Void
    ) async -> Outcome {
        guard permissionManager.isScreenRecordingGranted else {
            return .failed(message: String(localized: "Screen recording permission not granted. Open Settings to enable it."))
        }

        guard let provider = OCRRegionTranslator.overlayProvider(from: registry) else {
            return .failed(message: String(localized: "No providers enabled. Enable at least one in Settings."))
        }

        let shot: ScreenCaptureOCR.CapturedRegion
        do {
            shot = try await captureShot()
        } catch OCRError.captureCancelled {
            return .cancelled
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed(message: String(localized: "OCR failed: \(error.localizedDescription)"))
        }

        // Show the frozen shot at once; recognition and translation fill it in afterwards.
        onPlacement(shot.rect)
        onOriginal(shot.image)

        let regions: [OCRTextRegion]
        do {
            regions = try await ScreenCaptureOCR.recognizeTextRegions(in: shot.image).filter(\.isUsable)
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed(message: String(localized: "OCR failed: \(error.localizedDescription)"))
        }
        guard !regions.isEmpty else {
            return .failed(message: String(localized: "No text was recognized in the captured image"))
        }

        let sourceLanguage = OCRRegionTranslator.resolveSourceLanguage(for: regions)
        let targetLanguage = OCRRegionTranslator.resolveTargetLanguage(detectedSource: sourceLanguage)
        let image = shot.image
        let providerName = provider.displayName
        let isCJKTarget = Self.isCJK(targetLanguage)

        // Paragraphs: translating a whole paragraph reads far better than translating line by line,
        // while every line keeps its box so the paint can cover it exactly.
        let units = Self.plan(for: regions, in: image)
        guard !units.isEmpty else {
            return .failed(message: String(localized: "No text was recognized in the captured image"))
        }

        let total = units.count
        onStatus(String(localized: "Translating with \(providerName)… 0/\(total)"), false)

        let painter = ProgressiveOverlayPainter(
            image: image,
            units: units,
            total: total,
            providerName: providerName,
            isCJKTarget: isCJKTarget,
            scale: Self.captureScale(),
            onTranslated: { image in onTranslated(image) },
            onLayout: onLayout,
            onStatus: { status, complete in onStatus(status, complete) }
        )

        if Task.isCancelled { return .cancelled }

        do {
            try await OCRRegionTranslator.translateProgressive(
                texts: units.map(\.sourceText),
                using: provider,
                from: sourceLanguage,
                to: targetLanguage,
                onRegionUpdated: { snapshot in
                    painter.update(translations: snapshot)
                }
            )
        } catch is CancellationError {
            painter.flush()
            return .cancelled
        } catch {
            painter.flush()
            return .failed(message: String(localized: "Translation failed: \(error.localizedDescription)"))
        }

        painter.flush()
        if Task.isCancelled { return .cancelled }
        return painter.didPaint ? .shown : .failed(message: String(localized: "Translation returned empty result"))
    }

    // MARK: - Planning

    /// One paragraph or lone line to translate, with the boxes its translation must cover.
    struct UnitPlan: Sendable, Equatable {
        var lines: [OverlaySourceLine]
        var sourceText: String
    }

    /// Groups recognized regions into paragraphs and translates each into pixel-space lines.
    nonisolated static func plan(for regions: [OCRTextRegion], in image: CGImage) -> [UnitPlan] {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let lines = regions.map { region -> OverlayTextLine in
            let box = region.boundingBox
            return OverlayTextLine(
                text: region.trimmedText,
                box: CGRect(
                    x: box.minX * width,
                    y: height - box.maxY * height,
                    width: box.width * width,
                    height: box.height * height
                )
            )
        }
        let organized = OverlayLineGrouper.organize(lines)
        return organized.groups.compactMap { group in
            let members = group.map { organized.lines[$0] }
            guard !members.isEmpty else { return nil }
            return UnitPlan(
                lines: members.map { OverlaySourceLine(text: $0.text, box: $0.box) },
                sourceText: OverlayLineGrouper.joinedText(members)
            )
        }
    }

    /// Whether the target language is written in Chinese, Japanese or Korean, which shrink in place
    /// rather than running on sideways.
    nonisolated static func isCJK(_ languageCode: String) -> Bool {
        let prefix = languageCode.lowercased()
        return prefix.hasPrefix("zh") || prefix.hasPrefix("ja") || prefix.hasPrefix("ko")
    }

    /// Pixels per point of the capture (2 on a Retina display), used to size the readable floor.
    nonisolated static func captureScale() -> CGFloat {
        let screen = NSScreen.main ?? NSScreen.screens.first
        return max(screen?.backingScaleFactor ?? 2, 1)
    }
}

/// Throttled progressive recomposite so streaming OCR translations appear incrementally.
@MainActor
private final class ProgressiveOverlayPainter {
    let total: Int
    private let image: CGImage
    private let units: [ScreenshotTranslationOverlayCoordinator.UnitPlan]
    private let providerName: String
    private let isCJKTarget: Bool
    private let scale: CGFloat
    private let onTranslated: (CGImage) -> Void
    private let onLayout: ([InPlaceTranslationRenderer.Span]) -> Void
    /// The second argument is true once every unit has its translation.
    private let onStatus: (String, Bool) -> Void

    private var lastSnapshot: [String]
    private var lastPaintAt = Date.distantPast
    private var pendingPaint = false
    private var paintTask: Task<Void, Never>?
    private var paintedOnce = false

    var didPaint: Bool { paintedOnce }

    init(
        image: CGImage,
        units: [ScreenshotTranslationOverlayCoordinator.UnitPlan],
        total: Int,
        providerName: String,
        isCJKTarget: Bool,
        scale: CGFloat,
        onTranslated: @escaping (CGImage) -> Void,
        onLayout: @escaping ([InPlaceTranslationRenderer.Span]) -> Void,
        onStatus: @escaping (String, Bool) -> Void
    ) {
        self.image = image
        self.units = units
        self.total = total
        self.providerName = providerName
        self.isCJKTarget = isCJKTarget
        self.scale = scale
        self.onTranslated = onTranslated
        self.onLayout = onLayout
        self.onStatus = onStatus
        self.lastSnapshot = [String](repeating: "", count: units.count)
    }

    func update(translations: [String]) {
        lastSnapshot = translations
        let now = Date()
        if now.timeIntervalSince(lastPaintAt) >= 0.1 {
            lastPaintAt = now
            pendingPaint = false
            paintTask?.cancel()
            paintTask = nil
            paint()
            return
        }
        guard !pendingPaint else { return }
        pendingPaint = true
        paintTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard let self, !Task.isCancelled else { return }
            self.paintTask = nil
            guard self.pendingPaint else { return }
            self.pendingPaint = false
            self.lastPaintAt = Date()
            self.paint()
        }
    }

    func flush() {
        paintTask?.cancel()
        paintTask = nil
        pendingPaint = false
        paint()
    }

    private func paint() {
        var renderUnits: [OverlayRenderUnit] = []
        for (index, unit) in units.enumerated() where index < lastSnapshot.count {
            let translation = lastSnapshot[index].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !translation.isEmpty else { continue }
            renderUnits.append(OverlayRenderUnit(lines: unit.lines, translations: [translation]))
        }
        guard !renderUnits.isEmpty else { return }
        guard let rendering = InPlaceTranslationRenderer.render(
            image: image,
            units: renderUnits,
            isCJKTarget: isCJKTarget,
            scale: scale
        ) else { return }

        onTranslated(rendering.image)
        onLayout(rendering.spans)
        paintedOnce = true

        let done = lastSnapshot.filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.count
        if done >= total {
            onStatus(String(localized: "Done \(done)/\(total) · \(providerName)"), true)
        } else {
            onStatus(String(localized: "Translating with \(providerName)… \(done)/\(total)"), false)
        }
    }
}
