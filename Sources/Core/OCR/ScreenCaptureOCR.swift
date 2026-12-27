import AppKit
import ImageIO
import Vision
import os

enum ScreenCaptureOCR {
    private static let logger = Logger(subsystem: "com.nahida.MoePeek", category: "Capture")

    /// Atomically claim a one-shot flag. Returns `true` on first call, `false` thereafter.
    private static func claimOnce(_ lock: OSAllocatedUnfairLock<Bool>) -> Bool {
        lock.withLock { val in
            if val { return false }
            val = true
            return true
        }
    }

    /// Launch interactive screen capture, OCR the captured image, and return recognized text.
    static func captureAndRecognize() async throws -> String {
        let result = try await captureWithTextRegions()
        let text = result.regions
            .map(\.trimmedText)
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        if text.isEmpty {
            throw OCRError.noTextRecognized
        }
        return text
    }

    /// Launch interactive screen capture and OCR with bounding boxes retained.
    ///
    /// Used by the in-place overlay flow, which paints each translation back onto the
    /// original region instead of showing a separate result popup.
    /// A shot of a region the user drew, with the screen rectangle it came from.
    struct CapturedRegion: @unchecked Sendable {
        let image: CGImage
        let rect: CGRect
        let screenFrame: CGRect
    }

    /// The desktop as it was when the shortcut was pressed, one entry per screen.
    struct FrozenScreen: @unchecked Sendable {
        let frame: CGRect      // global screen coordinates, points
        let image: CGImage     // that screen's pixels
        let displayIndex: Int  // 1-based index used for `screencapture -D`
    }

    /// Pays the one-time model compile in a child process, so the first real capture is fast.
    ///
    /// Vision's first real recognition after install/boot can take ~30 s because accurate
    /// recognition compiles several ANE stages; a tiny blank 64×64 image returns in ~0.09 s
    /// without exercising them. A multilingual text page actually warms the same pipeline.
    static func warmUp() {
        Task { @MainActor in
            guard let image = makeWarmUpImage() else { return }
            Task.detached(priority: .utility) {
                let started = Date()
                do {
                    let regions = try await OCRHelper.recognize(image, characters: true)
                    let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
                    logger.notice("ocr warmup done regions=\(regions.count) elapsedMs=\(elapsedMs)")
                } catch {
                    let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
                    logger.error("ocr warmup failed error=\(error.localizedDescription, privacy: .private) elapsedMs=\(elapsedMs)")
                }
            }
        }
    }

    /// A real page with several scripts, so Vision loads the same detection/recognition stages
    /// a screenshot does instead of short-circuiting on a blank thumbnail.
    @MainActor
    private static func makeWarmUpImage() -> CGImage? {
        let width = 720
        let height = 360
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let lines = [
            "Warm up OCR 12345",
            "识别文字测试 中文",
            "繁體中文辨識",
            "日本語のテキスト",
            "한국어 텍스트",
        ]
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let font = NSFont.systemFont(ofSize: 28, weight: .regular)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.black,
        ]
        for (index, line) in lines.enumerated() {
            NSAttributedString(string: line, attributes: attributes)
                .draw(at: CGPoint(x: 32, y: height - 62 - index * 56))
        }
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    /// Photographs every screen before anything is shown over them.
    ///
    /// This is what makes a screenshot a screenshot: the user then picks a region on a still
    /// picture, so the moment they pressed the shortcut is what gets captured.
    ///
    /// Each display is captured with `screencapture -D <n>` rather than `-R <rect>`: with two
    /// displays arranged at different origins, `-R` rejects every rectangle ("could not create
    /// image from rect"), including ones well inside a single screen.
    static func freezeDesktop() async throws -> [FrozenScreen] {
        let screens: [(frame: CGRect, scale: CGFloat)] = await MainActor.run {
            NSScreen.screens.map { (frame: $0.frame, scale: $0.backingScaleFactor) }
        }
        guard !screens.isEmpty else { throw OCRError.captureReadFailed }

        var captured: [Int: CGImage] = [:]
        for index in 1...screens.count {
            do {
                if let image = try await captureDisplay(index) {
                    captured[index] = image
                } else {
                    logger.error("display capture failed index=\(index) of=\(screens.count)")
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logger.error("display capture threw index=\(index) error=\(error.localizedDescription, privacy: .private)")
            }
        }

        let frozen = pairFrozenScreens(
            captured: captured,
            screens: screens.map(\.frame),
            scales: screens.map(\.scale)
        )
        guard !frozen.isEmpty else { throw OCRError.captureReadFailed }
        return frozen
    }

    /// One-to-one screen capture pairing. A failed display never borrows another display's image.
    static func pairFrozenScreens(
        captured: [Int: CGImage],
        screens: [CGRect],
        scales: [CGFloat]
    ) -> [FrozenScreen] {
        guard screens.count == scales.count else { return [] }
        let allCaptured = captured.count == screens.count
        var unused = captured
        var frozen: [FrozenScreen] = []
        for (offset, frame) in screens.enumerated() {
            let index = offset + 1
            let scale = scales[offset]
            let expectedWidth = Int((frame.width * scale).rounded())
            let expectedHeight = Int((frame.height * scale).rounded())
            func matchesSize(_ image: CGImage) -> Bool {
                abs(image.width - expectedWidth) <= 2 && abs(image.height - expectedHeight) <= 2
            }

            var chosenKey: Int?
            if let exact = unused[index], matchesSize(exact) {
                chosenKey = index
            } else if allCaptured,
                      let match = unused.first(where: { $0.key != index && matchesSize($0.value) }) {
                // Some displays report a different order than NSScreen.screens; size + uniqueness is safe
                // only when every display succeeded, so no failed screen can borrow a capture.
                chosenKey = match.key
            }
            guard let chosenKey, let image = unused.removeValue(forKey: chosenKey) else {
                logger.error("display \(index) unavailable expected=\(expectedWidth)x\(expectedHeight) captured=\(captured.count)/\(screens.count)")
                continue
            }
            frozen.append(FrozenScreen(frame: frame, image: image, displayIndex: index))
        }
        return frozen
    }

    /// Runs `screencapture -D <index>` (1-based, main display first) and decodes the result.
    private static func captureDisplay(_ index: Int) async throws -> CGImage? {
        let tmpURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("moepeek_shot_\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-t", "png", "-D", String(index), tmpURL.path]

        let status = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
                let resumed = OSAllocatedUnfairLock(initialState: false)
                process.terminationHandler = { proc in
                    guard claimOnce(resumed) else { return }
                    continuation.resume(returning: proc.terminationStatus)
                }
                do {
                    try process.run()
                } catch {
                    guard claimOnce(resumed) else { return }
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            process.terminate()
        }

        guard status == 0 else { return nil }
        return try autoreleasepool {
            loadNormalizedImage(at: tmpURL)
        }
    }

    /// Freezes the desktop, lets the user draw a region on that still picture, and crops from it.
    static func captureRegion() async throws -> CapturedRegion {
        let frozen = try await freezeDesktop()

        let selection = await MainActor.run { RegionSelectionController() }
        guard let region = await selection.select(frozen: frozen) else {
            throw OCRError.captureCancelled
        }
        guard !Task.isCancelled else { throw CancellationError() }

        let screenFrames: [CGRect] = await MainActor.run { NSScreen.screens.map(\.frame) }
        let intersecting = screenFrames.filter { $0.intersects(region) }
        guard intersecting.count <= 1 else {
            logger.error("selection spans \(intersecting.count) displays; rejecting")
            throw OCRError.selectionSpansDisplays
        }
        guard let screenFrame = intersecting.first,
              let source = frozen.first(where: { $0.frame == screenFrame }) else {
            logger.error("selected display has no frozen frame")
            throw OCRError.captureReadFailed
        }

        // The frame is already taken, so the window can leave before anything else happens.
        try? await Task.sleep(for: .milliseconds(120))
        guard !Task.isCancelled else { throw CancellationError() }
        guard let image = crop(region, from: source) else {
            throw OCRError.captureReadFailed
        }
        return CapturedRegion(image: image, rect: region.integral, screenFrame: source.frame)
    }

    /// Crops a rectangle of the global point space out of a frozen screen's pixels.
    private static func crop(_ rect: CGRect, from screen: FrozenScreen) -> CGImage? {
        let scale = CGFloat(screen.image.width) / max(screen.frame.width, 1)
        let pixelRect = CGRect(
            x: (rect.minX - screen.frame.minX) * scale,
            y: (screen.frame.maxY - rect.maxY) * scale,
            width: rect.width * scale,
            height: rect.height * scale
        ).integral.intersection(
            CGRect(x: 0, y: 0, width: screen.image.width, height: screen.image.height)
        )
        guard !pixelRect.isNull, pixelRect.width >= 2, pixelRect.height >= 2 else { return nil }
        return screen.image.cropping(to: pixelRect)
    }

    /// Draws a region, captures it, and recognizes the text in it.
    static func captureWithTextRegions() async throws -> OCRCaptureResult {
        let shot = try await captureRegion()
        let regions = try await recognizeTextRegions(in: shot.image)
        guard regions.contains(where: \.isUsable) else {
            throw OCRError.noTextRecognized
        }
        return OCRCaptureResult(
            image: shot.image,
            regions: regions.filter(\.isUsable),
            captureRect: shot.rect,
            screenFrame: shot.screenFrame
        )
    }

    /// Reads a screenshot file and returns a plain 8-bit premultiplied RGBA bitmap.
    static func loadNormalizedImage(at url: URL) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldAllowFloat: false,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary),
              let raw = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return normalizeForVision(raw) ?? raw
    }

    /// Redraws into a device-RGB 8-bit context so Vision never sees P3/16-bit/odd alpha layouts.
    static func normalizeForVision(_ image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }

        // Skip redraw when already a plain 8-bit RGB(A) bitmap.
        if let space = image.colorSpace,
           space.model == .rgb,
           image.bitsPerComponent == 8,
           image.alphaInfo == .premultipliedLast || image.alphaInfo == .noneSkipLast {
            return image
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        return context.makeImage()
    }

    /// OCR with line-level geometry. Returns observations sorted in reading order
    /// (top → bottom, then left → right) so batch translation maps predictably.
    static func recognizeTextRegions(
        in image: CGImage,
        includeCharacterBoxes: Bool = false
    ) async throws -> [OCRTextRegion] {
        let candidates: [CGImage] = {
            let normalized = normalizeForVision(image)
            if let normalized, normalized !== image {
                return [normalized, image]
            }
            return [image]
        }()

        var lastError: Error = OCRError.imageUnreadable
        for candidate in candidates {
            do {
                return try await performTextRecognition(on: candidate, includeCharacterBoxes: includeCharacterBoxes)
            } catch {
                lastError = mapVisionError(error)
            }
        }
        throw lastError
    }

    private static func performTextRecognition(
        on image: CGImage,
        includeCharacterBoxes: Bool
    ) async throws -> [OCRTextRegion] {
        // Recognition runs in a child process: a long-lived one eventually loses its E5 runtime.
        let regions = try await OCRHelper.recognize(image, characters: includeCharacterBoxes)
        return sortedInReadingOrder(regions)
    }

    /// Surfaces Vision/ImageIO failures as actionable OCR errors instead of raw NSError dumps.
    private static func mapVisionError(_ error: Error) -> Error {
        let ns = error as NSError
        // CRImageReaderError domain appears as TextRecognition.CRImageReaderError.
        if ns.domain.contains("CRImageReader") || ns.domain.contains("TextRecognition") {
            return OCRError.imageUnreadable
        }
        if ns.domain.contains("CGImageSource") || ns.domain.contains("CGError") {
            return OCRError.captureReadFailed
        }
        return error
    }

    /// Sort by Vision's top edge (maxY desc), then left edge. Ties keep x order stable.
    static func sortedInReadingOrder(_ regions: [OCRTextRegion]) -> [OCRTextRegion] {
        regions.sorted { lhs, rhs in
            let lhsTop = lhs.boundingBox.maxY
            let rhsTop = rhs.boundingBox.maxY
            // Snap near-equal rows so multi-column lines still read left → right as a group.
            if abs(lhsTop - rhsTop) > 0.012 {
                return lhsTop > rhsTop
            }
            return lhs.boundingBox.minX < rhs.boundingBox.minX
        }
    }
}

enum OCRError: LocalizedError {
    case captureCancelled
    case captureReadFailed
    case noTextRecognized
    case imageUnreadable
    case ocrHelperFailed
    case ocrHelperTimedOut
    case selectionSpansDisplays

    var errorDescription: String? {
        switch self {
        case .captureCancelled:  String(localized: "Screen capture was cancelled")
        case .captureReadFailed: String(localized: "Failed to read the captured image")
        case .noTextRecognized:  String(localized: "No text was recognized in the captured image")
        case .imageUnreadable:   String(localized: "Could not decode the screenshot for OCR. Try selecting a smaller region.")
        case .ocrHelperFailed:   String(localized: "OCR helper failed")
        case .ocrHelperTimedOut: String(localized: "OCR helper timed out")
        case .selectionSpansDisplays: String(localized: "Select a region within one display")
        }
    }
}
