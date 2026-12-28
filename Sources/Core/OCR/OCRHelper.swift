import AppKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision
import os

/// Stage/code only: the helper never sends image bytes, recognized text, or API data back on error.
private struct OCRHelperFailure: Error {
    let stage: String
    let domain: String
    let code: Int
}

private struct OCRWorkerRequest: Codable {
    let path: String
    let characters: Bool
}

/// Resumes exactly once even when timeout, cancellation, and process termination race.
private final class ProcessExitWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Int32, Error>?
    private var continuation: CheckedContinuation<Int32, Error>?

    func install(_ continuation: CheckedContinuation<Int32, Error>) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func resume(_ result: Result<Int32, Error>) {
        lock.lock()
        if self.result != nil {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

/// Runs text recognition in a child of this same executable.
///
/// A worker is kept warm across requests so idle periods do not make the next capture pay the
/// 15–36s ANE compile cost again. Recognition uses the macOS 15+ Swift-native
/// `RecognizeTextRequest`; macOS 27's legacy `VNRecognizeTextRequest` (.accurate, revision 3)
/// has a known regression and is not used. A dead/broken worker is replaced and the request is
/// retried once.
enum OCRHelper {
    static let flag = "--ocr-helper"
    fileprivate static let workerFlag = "--ocr-worker"
    fileprivate static let logger = Logger(subsystem: "com.nahida.MoePeek", category: "OCR")
    /// The first recognition after boot can compile models for ~64s; give it ample room but never hang forever.
    fileprivate static let workerRequestTimeout: Duration = .seconds(120)

    /// When this process was started as the helper, recognizes the image and exits.
    /// Returns normally (and the app continues) when it was not.
    @MainActor
    static func runIfRequested() {
        let args = CommandLine.arguments
        if args.contains(workerFlag) {
            Task.detached(priority: .userInitiated) {
                await runWorkerLoop()
                exit(0)
            }
            // The child must never fall through into SwiftUI app setup.
            DispatchSemaphore(value: 0).wait()
            return
        }
        guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return }
        let path = args[index + 1]
        let wantsCharacters = args.contains("--characters")
        Task.detached(priority: .userInitiated) {
            do {
                let entries = try await recognizeEntries(imagePath: path, characters: wantsCharacters)
                let data = try JSONSerialization.data(withJSONObject: entries)
                FileHandle.standardOutput.write(data)
                exit(0)
            } catch {
                let failure = error as? OCRHelperFailure
                    ?? OCRHelperFailure(stage: "unknown", domain: String(describing: type(of: error)), code: 0)
                let line = "stage=\(failure.stage) domain=\(failure.domain) code=\(failure.code)\n"
                FileHandle.standardError.write(Data(line.utf8))
                exit(1)
            }
        }
        DispatchSemaphore(value: 0).wait()
    }

    // MARK: - Parent side

    /// Recognizes `image` through the persistent warm worker and returns its regions.
    static func recognize(_ image: CGImage, characters: Bool) async throws -> [OCRTextRegion] {
        let tmp = try writeTempPNG(image)
        defer { try? FileManager.default.removeItem(at: tmp) }
        return try await OCRWorkerPool.shared.recognize(imagePath: tmp.path, characters: characters)
    }

    fileprivate static func writeTempPNG(_ image: CGImage) throws -> URL {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("moepeek_ocr_\(UUID().uuidString).png")
        guard let destination = CGImageDestinationCreateWithURL(
            tmp as CFURL, UTType.png.identifier as CFString, 1, nil
        ) else { throw OCRError.captureReadFailed }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: tmp)
            throw OCRError.captureReadFailed
        }
        return tmp
    }

    fileprivate static func parseRegions(_ entries: [[String: Any]]) -> [OCRTextRegion] {
        entries.compactMap { entry -> OCRTextRegion? in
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

    // MARK: - Framed worker protocol

    fileprivate static func readFrame(from handle: FileHandle) throws -> Data {
        let header = try readExactly(handle, 4)
        var length: UInt32 = 0
        for byte in header {
            length = (length << 8) | UInt32(byte)
        }
        guard length > 0, length <= 16 * 1024 * 1024 else {
            throw OCRError.ocrHelperFailed
        }
        return try readExactly(handle, Int(length))
    }

    private static func readExactly(_ handle: FileHandle, _ count: Int) throws -> Data {
        var data = Data(capacity: count)
        while data.count < count {
            guard let chunk = try handle.read(upToCount: count - data.count), !chunk.isEmpty else {
                throw OCRError.ocrHelperFailed
            }
            data.append(chunk)
        }
        return data
    }

    fileprivate static func writeFrame(_ payload: Data, to handle: FileHandle) throws {
        var length = UInt32(payload.count).bigEndian
        let header = Data(bytes: &length, count: 4)
        try handle.write(contentsOf: header)
        try handle.write(contentsOf: payload)
    }

    // MARK: - Worker side

    private static func runWorkerLoop() async {
        while true {
            let frame: Data
            do {
                frame = try readFrame(from: FileHandle.standardInput)
            } catch {
                break
            }
            let request: OCRWorkerRequest
            let payload: Data
            do {
                request = try JSONDecoder().decode(OCRWorkerRequest.self, from: frame)
                let entries = try await recognizeEntries(imagePath: request.path, characters: request.characters)
                payload = try JSONSerialization.data(withJSONObject: ["ok": true, "regions": entries])
            } catch {
                let failure = error as? OCRHelperFailure
                    ?? OCRHelperFailure(stage: "protocol", domain: String(describing: type(of: error)), code: 0)
                let failureObject: [String: Any] = [
                    "ok": false,
                    "stage": failure.stage,
                    "domain": failure.domain,
                    "code": failure.code,
                ]
                guard let data = try? JSONSerialization.data(withJSONObject: failureObject) else { break }
                payload = data
            }
            do {
                try writeFrame(payload, to: FileHandle.standardOutput)
            } catch {
                break
            }
        }
    }

    private static func recognizeEntries(imagePath: String, characters: Bool) async throws -> [[String: Any]] {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: imagePath) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw OCRHelperFailure(stage: "load-image", domain: "MoePeek.OCR", code: 1)
        }
        // macOS 27's legacy VNRecognizeTextRequest(.accurate, revision 3) has a known regression:
        // first request compiles for 15–36s and later requests can return empty/E5RT errors.
        // The macOS 15+ Swift-native request is the supported path (project minimum is macOS 15).
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = true
        request.recognitionLanguages = [
            Locale.Language(identifier: "zh-Hans"),
            Locale.Language(identifier: "zh-Hant"),
            Locale.Language(identifier: "en-US"),
            Locale.Language(identifier: "ja-JP"),
            Locale.Language(identifier: "ko-KR"),
        ]
        let observations: [RecognizedTextObservation]
        do {
            observations = try await request.perform(on: image)
        } catch {
            let ns = error as NSError
            throw OCRHelperFailure(stage: "vision", domain: ns.domain, code: ns.code)
        }

        var entries: [[String: Any]] = []
        for observation in observations {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let raw = candidate.string
            var start = raw.startIndex
            while start < raw.endIndex, raw[start].isWhitespace { start = raw.index(after: start) }
            var end = raw.endIndex
            while end > start {
                let previous = raw.index(before: end)
                if raw[previous].isWhitespace { end = previous } else { break }
            }
            let trimmedRange = start..<end
            let text = String(raw[trimmedRange])
            guard !text.isEmpty else { continue }
            let box = observation.boundingBox.cgRect
            var entry: [String: Any] = [
                "text": text,
                "box": [box.minX, box.minY, box.width, box.height],
                "confidence": Double(candidate.confidence),
            ]
            if characters {
                var boxes: [[Double]] = []
                var index = trimmedRange.lowerBound
                while index < trimmedRange.upperBound {
                    let next = raw.index(after: index)
                    if let character = candidate.boundingBox(for: index..<next) {
                        let b = character.boundingBox.cgRect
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
        return entries
    }
}

// MARK: - Persistent worker client

private enum WorkerReported: Error {
    case loadImage
    case failed
}

/// One child process speaking framed requests/responses over stdin/stdout.
private final class OCRWorkerConnection: @unchecked Sendable {
    private let process = Process()
    private let inputPipe = Pipe()
    private let outputPipe = Pipe()
    private let lock = NSLock()
    private var terminated = false

    init(executable: URL) throws {
        process.executableURL = executable
        process.arguments = [OCRHelper.workerFlag]
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    func request(path: String, characters: Bool) async throws -> [String: Any] {
        let request = OCRWorkerRequest(path: path, characters: characters)
        let data = try JSONEncoder().encode(request)
        try OCRHelper.writeFrame(data, to: inputPipe.fileHandleForWriting)

        let readHandle = outputPipe.fileHandleForReading
        let readTask = Task.detached(priority: .userInitiated) {
            try? OCRHelper.readFrame(from: readHandle)
        }
        let timeoutTask = Task {
            try? await Task.sleep(for: OCRHelper.workerRequestTimeout)
            guard !Task.isCancelled else { return }
            self.terminate()
        }
        defer { timeoutTask.cancel() }

        // Cancellation must not kill the worker: a half-finished compile is expensive, and a
        // canceled request that finishes in the background keeps the model warm for the next OCR.
        // Wait for the framed response first so the stdin/stdout protocol stays in sync.
        let frame: Data? = await readTask.value
        if Task.isCancelled { throw CancellationError() }
        guard let frame,
              let object = try? JSONSerialization.jsonObject(with: frame) as? [String: Any] else {
            throw OCRError.ocrHelperFailed
        }
        return object
    }

    func terminate() {
        lock.lock()
        if terminated {
            lock.unlock()
            return
        }
        terminated = true
        let running = process.isRunning
        let pid = process.processIdentifier
        lock.unlock()
        guard running else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.process.isRunning else { return }
            kill(pid, SIGKILL)
        }
    }
}

/// Serializes OCR requests and keeps one warm worker alive across calls. Failed workers are
/// dropped and recreated; no arbitrary lifetime timer is needed.
private actor OCRWorkerPool {
    static let shared = OCRWorkerPool()
    private var connection: OCRWorkerConnection?
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func recognize(imagePath: String, characters: Bool) async throws -> [OCRTextRegion] {
        let started = Date()
        guard await acquire() else { throw CancellationError() }
        defer { release() }

        var lastError: Error = OCRError.ocrHelperFailed
        for attempt in 0..<2 {
            do {
                let conn = try ensureConnection()
                let response = try await conn.request(path: imagePath, characters: characters)
                if (response["ok"] as? Bool) == true {
                    guard let entries = response["regions"] as? [[String: Any]] else {
                        throw OCRError.ocrHelperFailed
                    }
                    let regions = OCRHelper.parseRegions(entries)
                    let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
                    OCRHelper.logger.notice("ocr worker ok regions=\(regions.count) chars=\(characters) elapsedMs=\(elapsedMs)")
                    return regions
                }
                let stage = response["stage"] as? String ?? "unknown"
                throw stage == "load-image" ? WorkerReported.loadImage : WorkerReported.failed
            } catch is CancellationError {
                // Keep the warmed worker alive for the next request.
                OCRHelper.logger.error("ocr worker request cancelled elapsedMs=\(Int(Date().timeIntervalSince(started) * 1000))")
                throw CancellationError()
            } catch let reported as WorkerReported {
                if case .loadImage = reported { throw OCRError.captureReadFailed }
                lastError = reported
                dropConnection()
                if attempt == 0, !Task.isCancelled { continue }
                throw OCRError.ocrHelperFailed
            } catch {
                lastError = error
                dropConnection()
                if attempt == 0, !Task.isCancelled { continue }
                throw OCRError.ocrHelperFailed
            }
        }
        throw lastError
    }

    private func acquire() async -> Bool {
        if !busy {
            busy = true
            return true
        }
        await withCheckedContinuation { waiters.append($0) }
        if Task.isCancelled {
            release()
            return false
        }
        return true
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    private func ensureConnection() throws -> OCRWorkerConnection {
        if let connection { return connection }
        guard let executable = Bundle.main.executableURL else { throw OCRError.captureReadFailed }
        let conn = try OCRWorkerConnection(executable: executable)
        connection = conn
        return conn
    }

    private func dropConnection() {
        connection?.terminate()
        connection = nil
    }
}
