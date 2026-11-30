import AppKit
import ImageIO
import Vision
import os

enum ScreenCaptureOCR {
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
    }

    /// Photographs every screen before anything is shown over them.
    ///
    /// This is what makes a screenshot a screenshot: the user then picks a region on a still
    /// picture, so the moment they pressed the shortcut is the moment that gets captured. Reading
    /// the screen after the drag instead would catch whatever moved in the meantime.
    static func freezeDesktop() async throws -> [FrozenScreen] {
        let screens = await MainActor.run {
            NSScreen.screens.map { (screen: $0, frame: $0.frame) }
        }
        guard !screens.isEmpty else { throw OCRError.captureReadFailed }

        var frozen: [FrozenScreen] = []
        for entry in screens {
            guard let image = try await capture(
                rect: entry.frame,
                relativeToDesktop: false
            ) else { continue }
            frozen.append(FrozenScreen(frame: entry.frame, image: image))
        }
        guard !frozen.isEmpty else { throw OCRError.captureReadFailed }
        return frozen
    }

    /// Runs `screencapture` for a rectangle and returns the decoded image.
    /// `rect` is in the global point space used by `NSScreen`; `screencapture` counts from the main
    /// screen's top-left, so the y axis is flipped here.
    private static func capture(rect: CGRect, relativeToDesktop: Bool) async throws -> CGImage? {
        let mainMaxY = await MainActor.run { NSScreen.screens.first?.frame.maxY ?? 0 }
        let cgRect = CGRect(
            x: rect.minX,
            y: mainMaxY - rect.maxY,
            width: rect.width,
            height: rect.height
        ).integral

        let tmpURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("moepeek_shot_\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = [
            "-x", "-t", "png",
            "-R", "\(Int(cgRect.minX)),\(Int(cgRect.minY)),\(Int(cgRect.width)),\(Int(cgRect.height))",
            tmpURL.path,
        ]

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
            guard let normalized = loadNormalizedImage(at: tmpURL) else {
                throw OCRError.captureReadFailed
            }
            return normalized
        }
    }

    /// Freezes the desktop, lets the user draw a region on that still picture, and crops from it.
    static func captureRegion() async throws -> CapturedRegion {
        let frozen = try await freezeDesktop()

        let selection = await MainActor.run { RegionSelectionController() }
        guard let region = await selection.select(frozen: frozen) else {
            throw OCRError.captureCancelled
        }

        guard let source = frozen.first(where: { $0.frame.intersects(region) }) ?? frozen.first else {
            throw OCRError.captureReadFailed
        }

        // The frame is already taken, so the window can leave before anything else happens.
        try? await Task.sleep(for: .milliseconds(120))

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
        try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)

            let request = VNRecognizeTextRequest { request, error in
                guard claimOnce(resumed) else { return }

                if let error {
                    continuation.resume(throwing: mapVisionError(error))
                    return
                }

                let observations = request.results as? [VNRecognizedTextObservation] ?? []
                let regions = observations.compactMap { observation -> OCRTextRegion? in
                    guard let candidate = observation.topCandidates(1).first else { return nil }
                    let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return nil }
                    var characterBoxes: [CGRect] = []
                    if includeCharacterBoxes {
                        // Vision answers per character; measuring them here keeps selection exact.
                        characterBoxes.reserveCapacity(text.count)
                        var index = text.startIndex
                        while index < text.endIndex {
                            let next = text.index(after: index)
                            if let observationForCharacter = try? candidate.boundingBox(for: index..<next) {
                                characterBoxes.append(observationForCharacter.boundingBox)
                            } else {
                                characterBoxes.append(.zero)
                            }
                            index = next
                        }
                    }
                    return OCRTextRegion(
                        text: text,
                        boundingBox: observation.boundingBox,
                        confidence: candidate.confidence,
                        characterBoxes: characterBoxes
                    )
                }
                continuation.resume(returning: sortedInReadingOrder(regions))
            }

            request.recognitionLevel = .accurate
            request.automaticallyDetectsLanguage = true
            request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"]
            request.usesLanguageCorrection = true

            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            do {
                try handler.perform([request])
            } catch {
                guard claimOnce(resumed) else { return }
                continuation.resume(throwing: mapVisionError(error))
            }
        }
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

    var errorDescription: String? {
        switch self {
        case .captureCancelled:  String(localized: "Screen capture was cancelled")
        case .captureReadFailed: String(localized: "Failed to read the captured image")
        case .noTextRecognized:  String(localized: "No text was recognized in the captured image")
        case .imageUnreadable:   String(localized: "Could not decode the screenshot for OCR. Try selecting a smaller region.")
        }
    }
}
