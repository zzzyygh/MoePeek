import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Runs text recognition in a short-lived child of this same executable.
///
/// Vision's E5 runtime breaks inside a long-lived process: after about a day the first capture
/// fails with "E5RT Error: create_precompiled_compute_operation ... Code: 13", and every later
/// request in that process fails too, including fresh ones and CPU-pinned ones. A child process
/// starts with clean state and a warm-cache recognition costs a few hundred milliseconds, so each
/// capture gets its own. The first recognition after boot pays for compiling the models; `warmUp`
/// pays that in the background at launch.
enum OCRHelper {
    static let flag = "--ocr-helper"

    /// When this process was started as the helper, recognizes the image and exits.
    /// Returns normally (and the app continues) when it was not.
    @MainActor
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return }
        let path = args[index + 1]
        let wantsCharacters = args.contains("--characters")
        let json = (try? recognizeInHelper(imagePath: path, characters: wantsCharacters)) ?? "[]"
        FileHandle.standardOutput.write(Data(json.utf8))
        exit(0)
    }

    // MARK: - Parent side

    /// Recognizes `image` in a child process and returns its regions.
    static func recognize(_ image: CGImage, characters: Bool) async throws -> [OCRTextRegion] {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("moepeek_ocr_\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let destination = CGImageDestinationCreateWithURL(
            tmp as CFURL, UTType.png.identifier as CFString, 1, nil
        ) else { throw OCRError.captureReadFailed }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw OCRError.captureReadFailed }

        guard let executable = Bundle.main.executableURL else { throw OCRError.captureReadFailed }
        let process = Process()
        process.executableURL = executable
        process.arguments = [flag, tmp.path] + (characters ? ["--characters"] : [])
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        let data: Data = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { _ in
                continuation.resume(returning: pipe.fileHandleForReading.readDataToEndOfFile())
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }

        guard let entries = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw OCRError.imageUnreadable
        }
        return entries.compactMap { entry in
            guard let text = entry["text"] as? String,
                  let box = entry["box"] as? [Double], box.count == 4 else { return nil }
            let chars = (entry["chars"] as? [[Double]] ?? []).map { values -> CGRect in
                guard values.count == 4 else { return .zero }
                return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
            }
            return OCRTextRegion(
                text: text,
                boundingBox: CGRect(x: box[0], y: box[1], width: box[2], height: box[3]),
                confidence: Float(entry["confidence"] as? Double ?? 0),
                characterBoxes: chars
            )
        }
    }

    // MARK: - Helper side

    private static func recognizeInHelper(imagePath: String, characters: Bool) throws -> String {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: imagePath) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw OCRError.captureReadFailed
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.revision = VNRecognizeTextRequest.currentRevision
        request.automaticallyDetectsLanguage = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"]
        request.usesLanguageCorrection = true
        try VNSequenceRequestHandler().perform([request], on: image)

        var entries: [[String: Any]] = []
        for observation in (request.results ?? []) {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            var entry: [String: Any] = [
                "text": text,
                "box": [observation.boundingBox.minX, observation.boundingBox.minY,
                        observation.boundingBox.width, observation.boundingBox.height],
                "confidence": Double(candidate.confidence),
            ]
            if characters {
                var boxes: [[Double]] = []
                var index = text.startIndex
                while index < text.endIndex {
                    let next = text.index(after: index)
                    if let character = try? candidate.boundingBox(for: index..<next) {
                        let b = character.boundingBox
                        boxes.append([b.minX, b.minY, b.width, b.height])
                    } else {
                        boxes.append([0, 0, 0, 0])
                    }
                    index = next
                }
                entry["chars"] = boxes
            }
            entries.append(entry)
        }
        let data = try JSONSerialization.data(withJSONObject: entries)
        return String(decoding: data, as: UTF8.self)
    }
}
