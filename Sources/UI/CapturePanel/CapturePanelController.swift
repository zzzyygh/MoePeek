import AppKit
import CoreGraphics
import Foundation
import os

/// User-visible outcome of a capture panel action. Keeping it structured stops callers from
/// re-parsing already-localized toast text.
enum CaptureFeedback: Equatable {
    case copiedText(lineCount: Int)
    case copiedImage
    case saved
    case failed(String)

    var message: String {
        switch self {
        case let .copiedText(lineCount):
            String(localized: "Copied \(lineCount) line(s)")
        case .copiedImage:
            String(localized: "Copied image")
        case .saved:
            String(localized: "Saved")
        case let .failed(message):
            message
        }
    }
}

/// One panel for a capture: the shot at its own size, a text-selection layer that copies letters
/// like a text editor, and annotation tools that draw straight onto it. No second window, no jump.
@MainActor
final class CapturePanelController {
    var onFeedback: ((CaptureFeedback) -> Void)?
    var onCancel: (() -> Void)?

    /// What the pointer does on the image.
    private enum Mode: Equatable {
        case selectingText
        /// Picking and moving existing shapes.
        case selectingObject
        case annotating(AnnotationTool)
    }

    private var panel: NSPanel?
    private var canvas: AnnotationCanvasView?
    private var copyLayer: OverlayCopyLayer?
    private var toolButtons: [String: NSButton] = [:]
    private var undoButton: NSButton?
    private var redoButton: NSButton?

    private var shot: CGImage?
    private var annotations: [Annotation] = []
    private var undoStack: [[Annotation]] = []
    private var redoStack: [[Annotation]] = []
    private var mode: Mode = .selectingText
    private var color: NSColor = .systemRed
    private var lineWidth: CGFloat = 4
    private var keyMonitor: Any?
    private var ocrTask: Task<Void, Never>?
    private var recognitionToken = UUID()
    private static let logger = Logger(subsystem: "com.nahida.MoePeek", category: "CapturePanel")

    /// Two rows: tools on top, actions below. One row overflowed and lost its left-most buttons.
    private let toolbarHeight: CGFloat = 78
    private let minimumWidth: CGFloat = 640

    struct Layout: Equatable {
        let windowOrigin: CGPoint
        let size: CGSize
        let imageFrame: CGRect
        let toolbarFrame: CGRect

        /// Global origin of the image area; must equal the selected screen rect.
        var imageGlobalOrigin: CGPoint {
            CGPoint(x: windowOrigin.x + imageFrame.minX, y: windowOrigin.y + imageFrame.minY)
        }
    }

    /// Places the image exactly on `rect` and chooses the toolbar side that fits on screen.
    static func layout(
        for rect: CGRect,
        visibleFrame: CGRect,
        toolbarHeight: CGFloat = 78,
        minimumWidth: CGFloat = 640
    ) -> Layout {
        // The image keeps its own size and must land exactly on the selected screen rect.
        // Extra width only hosts the centered toolbar; never clamp the window in a way that moves the image.
        let width = max(rect.width, min(minimumWidth, visibleFrame.width - 40))
        let imageX = (width - rect.width) / 2
        let height = rect.height + toolbarHeight
        // Prefer the toolbar above, fall back below when the selection touches the top edge.
        // If neither side has full room, keep the image exact and let the toolbar clip off-screen.
        let toolbarOnTop = rect.maxY + toolbarHeight <= visibleFrame.maxY
            || rect.minY - toolbarHeight < visibleFrame.minY
        let windowOrigin = CGPoint(
            x: rect.minX - imageX,
            y: toolbarOnTop ? rect.minY : rect.minY - toolbarHeight
        )
        let imageFrame = CGRect(
            origin: CGPoint(x: imageX, y: toolbarOnTop ? 0 : toolbarHeight),
            size: CGSize(width: rect.width, height: rect.height)
        )
        let toolbarFrame = CGRect(
            x: 0,
            y: toolbarOnTop ? rect.height : 0,
            width: width,
            height: toolbarHeight
        )
        return Layout(
            windowOrigin: windowOrigin,
            size: CGSize(width: width, height: height),
            imageFrame: imageFrame,
            toolbarFrame: toolbarFrame
        )
    }

    // MARK: - Lifecycle

    /// - Parameters:
    ///   - spans: Characters already known (a translated image); OCR is skipped when given.
    ///   - recognizes: Whether to run OCR and copy the text on open.
    func present(
        image: CGImage,
        at rect: CGRect,
        spans: [InPlaceTranslationRenderer.Span]? = nil,
        recognizes: Bool = true
    ) {
        dismiss()
        shot = image
        annotations = []
        undoStack = []
        redoStack = []
        mode = .selectingText

        let screen = NSScreen.screens.first { $0.frame.intersects(rect) }
            ?? NSScreen.main
            ?? NSScreen.screens[0]
        let layout = Self.layout(for: rect, visibleFrame: screen.visibleFrame)
        let width = layout.size.width
        let height = layout.size.height
        let imageFrame = layout.imageFrame

        let panel = CapturePanel(
            contentRect: CGRect(origin: layout.windowOrigin, size: layout.size),
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        // Above ordinary floating panels: Option+S opened behind other apps' windows otherwise.
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // Only the toolbar drags the window. Leaving this on let a click that missed the image
        // views move the whole panel, which read as the tools not working.
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false

        let container = NSView(frame: CGRect(x: 0, y: 0, width: width, height: height))
        container.wantsLayer = true

        // The image area is exactly the shot, centred when the toolbar made the window wider.
        let canvas = AnnotationCanvasView(frame: imageFrame)
        canvas.image = image
        canvas.autoresizingMask = [.minXMargin, .maxXMargin]
        canvas.onCommit = { [weak self] annotation in
            self?.commit(annotation)
        }
        canvas.onChange = { [weak self] updated in
            self?.applyEditedAnnotations(updated)
        }
        canvas.onSelectionChange = { [weak self] annotation in
            self?.selectionChanged(to: annotation)
        }
        container.addSubview(canvas)
        self.canvas = canvas

        let copyLayer = OverlayCopyLayer(frame: imageFrame)
        copyLayer.autoresizingMask = [.minXMargin, .maxXMargin]
        copyLayer.imagePixelSize = CGSize(width: image.width, height: image.height)
        copyLayer.onCopy = { [weak self] text in
            self?.onFeedback?(.copiedText(lineCount: Self.lineCount(text)))
        }
        copyLayer.onCopyFailed = { [weak self] in
            self?.onFeedback?(.failed(String(localized: "Could not copy to clipboard")))
        }
        copyLayer.onEscape = { [weak self] in self?.close() }
        container.addSubview(copyLayer)
        self.copyLayer = copyLayer

        let toolbar = makeToolbar(width: width)
        toolbar.frame = layout.toolbarFrame
        container.addSubview(toolbar)

        panel.contentView = container
        panel.setFrame(CGRect(origin: layout.windowOrigin, size: layout.size), display: true)
        self.panel = panel

        NSApp.activate(ignoringOtherApps: true)
        panel.orderFrontRegardless()
        panel.makeKey()
        applyMode()
        installKeyMonitor()

        if let spans {
            copyLayer.spans = spans
        } else if recognizes {
            recognizeWholeImage()
        }
    }

    /// Swaps the picture while leaving the toolbar, annotations and selection in place.
    func updateImage(_ image: CGImage) {
        guard let canvas, let copyLayer else { return }
        shot = image
        canvas.image = image
        copyLayer.imagePixelSize = CGSize(width: image.width, height: image.height)
    }

    /// Where the translations landed, for character selection over a translated image.
    func setSpans(_ spans: [InPlaceTranslationRenderer.Span]) {
        copyLayer?.spans = spans
        canvas?.snapLines = spans.map(\.box)
    }

    func dismiss() {
        ocrTask?.cancel()
        ocrTask = nil
        recognitionToken = UUID()
        removeKeyMonitor()
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        canvas = nil
        copyLayer = nil
        toolButtons = [:]
        undoButton = nil
        redoButton = nil
        shot = nil
        annotations = []
    }

    var isVisible: Bool { panel?.isVisible ?? false }

    /// Esc and Delete work wherever focus is, including inside a text field.
    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel?.isVisible == true else { return event }
            switch event.keyCode {
            case 53:   // Esc: an open text field is cancelled first, otherwise the panel closes.
                if self.canvas?.isEditingText == true {
                    self.canvas?.cancelTextEditing()
                    return nil
                }
                self.close()
                return nil
            case 51, 117:   // Delete / Forward delete
                if self.canvas?.deleteSelection() == true { return nil }
                return event
            default:
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func close() {
        onCancel?()
        dismiss()
    }

    /// Switches what the pointer does, so text selection and annotation never fight over clicks.
    private func applyMode() {
        let usesCanvas: Bool
        switch mode {
        case .selectingText: usesCanvas = false
        case .selectingObject, .annotating: usesCanvas = true
        }
        let picksObjects: Bool
        if case .selectingObject = mode { picksObjects = true } else { picksObjects = false }
        copyLayer?.isHidden = usesCanvas
        canvas?.isEditingEnabled = usesCanvas
        canvas?.isObjectSelecting = picksObjects
        if !picksObjects { canvas?.clearSelection() }
        panel?.makeFirstResponder(usesCanvas ? canvas : copyLayer)
        refreshToolButtons()
        refreshUndoButtons()
    }

    // MARK: - Recognition

    private func recognizeWholeImage() {
        ocrTask?.cancel()
        guard let shot, let copyLayer else { return }
        let token = UUID()
        recognitionToken = token
        let pasteboardCountAtStart = NSPasteboard.general.changeCount
        ocrTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.recognitionToken == token { self.ocrTask = nil }
            }
            do {
                let regions = try await ScreenCaptureOCR.recognizeTextRegions(
                    in: shot,
                    includeCharacterBoxes: true
                )
                guard !Task.isCancelled, self.recognitionToken == token, self.panel?.isVisible == true else { return }
                let usable = regions.filter(\.isUsable)
                guard !usable.isEmpty else {
                    self.onFeedback?(.failed(String(localized: "No text found")))
                    return
                }
                let text = usable.map(\.trimmedText).filter { !$0.isEmpty }.joined(separator: "\n")
                let spans = Self.spans(for: usable, in: shot)
                guard !Task.isCancelled, self.recognitionToken == token, self.panel?.isVisible == true else { return }
                copyLayer.spans = spans
                self.canvas?.snapLines = spans.map(\.box)
                guard NSPasteboard.general.changeCount == pasteboardCountAtStart else {
                    // Someone copied new content while OCR ran; never overwrite it with this older shot.
                    Self.logger.info("skip auto-copy: pasteboard changed during OCR")
                    return
                }
                guard ClipboardWriter.writeString(text) else {
                    self.onFeedback?(.failed(String(localized: "Could not copy to clipboard")))
                    return
                }
                self.onFeedback?(.copiedText(lineCount: Self.lineCount(text)))
            } catch is CancellationError {
                // The panel was closed or replaced; leave its successor alone.
            } catch {
                guard !Task.isCancelled, self.recognitionToken == token, self.panel?.isVisible == true else { return }
                // Recognition is optional; the shot itself is still usable, but failures stay visible.
                self.onFeedback?(.failed(String(localized: "OCR failed: \(error.localizedDescription)")))
            }
        }
    }

    private static func spans(for regions: [OCRTextRegion], in image: CGImage) -> [InPlaceTranslationRenderer.Span] {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        var order = 0
        var spans: [InPlaceTranslationRenderer.Span] = []
        for region in regions {
            let box = region.boundingBox
            let pixelBox = CGRect(
                x: box.minX * width,
                y: height - box.maxY * height,
                width: box.width * width,
                height: box.height * height
            )
            let text = region.trimmedText
            guard !text.isEmpty else { continue }

            var characters: [InPlaceTranslationRenderer.CharacterBox] = []
            if region.characterBoxes.count == text.count {
                // Vision's own per-character boxes: exact hit testing, whatever the typeface.
                for (offset, character) in text.enumerated() {
                    let normalized = region.characterBoxes[offset]
                    guard normalized.width > 0, normalized.height > 0 else { continue }
                    let characterBox = CGRect(
                        x: normalized.minX * width,
                        y: height - normalized.maxY * height,
                        width: normalized.width * width,
                        height: normalized.height * height
                    )
                    characters.append(InPlaceTranslationRenderer.CharacterBox(
                        text: String(character),
                        box: characterBox,
                        order: order,
                        line: 0
                    ))
                    order += 1
                }
            } else {
                // Fallback: derive from the line's width when Vision gave no character boxes.
                let isCJK = text.first?.isCJKCharacter ?? false
                characters = InPlaceTranslationRenderer.characterBoxes(
                    text: text, box: pixelBox, isCJK: isCJK, startingOrder: order
                )
                order = (characters.last?.order ?? order) + 1
            }
            guard !characters.isEmpty else { continue }
            spans.append(InPlaceTranslationRenderer.Span(text: text, box: pixelBox, characters: characters))
        }
        return spans
    }

    private static func lineCount(_ text: String) -> Int {
        text.split(separator: "\n", omittingEmptySubsequences: true).count
    }

    // MARK: - Annotations

    /// Applied after a drag, a re-edit or a resize: the canvas already holds the new list.
    private func applyEditedAnnotations(_ updated: [Annotation]) {
        undoStack.append(annotations)
        redoStack.removeAll()
        annotations = updated
        canvas?.annotations = annotations
        refreshUndoButtons()
    }

    /// Keeps the colour well and slider in step with whatever is selected.
    private func selectionChanged(to annotation: Annotation?) {
        guard let annotation else { return }
        color = annotation.color
        lineWidth = annotation.tool == .text
            ? (annotation.fontSize ?? AnnotationRenderer.maxTextSize(for: annotation.lineWidth)) / 6
            : annotation.lineWidth
        refreshToolButtons()
    }

    private func commit(_ annotation: Annotation) {
        undoStack.append(annotations)
        redoStack.removeAll()
        annotations.append(annotation)
        canvas?.annotations = annotations
        refreshUndoButtons()
    }

    private func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(annotations)
        annotations = previous
        canvas?.annotations = annotations
        refreshUndoButtons()
    }

    private func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(annotations)
        annotations = next
        canvas?.annotations = annotations
        refreshUndoButtons()
    }

    private func refreshUndoButtons() {
        undoButton?.isEnabled = !undoStack.isEmpty
        redoButton?.isEnabled = !redoStack.isEmpty
    }


    // MARK: - Toolbar

    private func makeToolbar(width: CGFloat) -> NSView {
        let bar = DraggableToolbar(frame: CGRect(x: 0, y: 0, width: width, height: toolbarHeight))
        bar.material = .hudWindow
        bar.blendingMode = .withinWindow
        bar.state = .active

        let rows = NSStackView()
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 4
        rows.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
        rows.translatesAutoresizingMaskIntoConstraints = false

        // Row 1: what the pointer does, its colour and weight, and undo.
        let tools = NSStackView()
        tools.orientation = .horizontal
        tools.spacing = 4
        tools.alignment = .centerY

        let select = iconButton(
            "text.cursor",
            tooltip: String(localized: "Select text"),
            action: #selector(selectTextTapped),
            key: "select"
        )
        tools.addArrangedSubview(select)

        let selectObject = iconButton(
            "arrow.up.and.down.and.arrow.left.and.right",
            tooltip: String(localized: "Move / edit object"),
            action: #selector(selectObjectTapped),
            key: "object"
        )
        tools.addArrangedSubview(selectObject)

        tools.addArrangedSubview(separator())

        for tool in AnnotationTool.allCases {
            let button = iconButton(
                tool.symbolName,
                tooltip: tool.title,
                action: #selector(toolTapped(_:)),
                key: tool.rawValue
            )
            button.tag = AnnotationTool.allCases.firstIndex(of: tool) ?? 0
            tools.addArrangedSubview(button)
        }

        tools.addArrangedSubview(separator())

        let colorWell = NSColorWell(frame: .zero)
        colorWell.translatesAutoresizingMaskIntoConstraints = false
        colorWell.color = color
        colorWell.target = self
        colorWell.action = #selector(colorChanged(_:))
        colorWell.widthAnchor.constraint(equalToConstant: 36).isActive = true
        colorWell.heightAnchor.constraint(equalToConstant: 22).isActive = true
        tools.addArrangedSubview(colorWell)

        let slider = NSSlider(value: Double(lineWidth), minValue: 1, maxValue: 16, target: self, action: #selector(widthChanged(_:)))
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.widthAnchor.constraint(equalToConstant: 90).isActive = true
        tools.addArrangedSubview(slider)

        tools.addArrangedSubview(separator())

        let undoButton = makeButton(String(localized: "Undo"), action: #selector(undoTapped))
        let redoButton = makeButton(String(localized: "Redo"), action: #selector(redoTapped))
        self.undoButton = undoButton
        self.redoButton = redoButton
        tools.addArrangedSubview(undoButton)
        tools.addArrangedSubview(redoButton)

        // Row 2: what to do with the result.
        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.spacing = 6
        actions.alignment = .centerY
        let clearAll = NSButton()
        clearAll.image = NSImage(systemSymbolName: "trash", accessibilityDescription: String(localized: "Clear all annotations"))
        clearAll.toolTip = String(localized: "Clear all annotations")
        clearAll.bezelStyle = .texturedRounded
        clearAll.target = self
        clearAll.action = #selector(clearAllTapped)
        clearAll.translatesAutoresizingMaskIntoConstraints = false
        clearAll.widthAnchor.constraint(equalToConstant: 30).isActive = true
        clearAll.heightAnchor.constraint(equalToConstant: 24).isActive = true
        actions.addArrangedSubview(clearAll)

        actions.addArrangedSubview(makeButton(String(localized: "Copy text"), action: #selector(copyTextTapped)))
        actions.addArrangedSubview(makeButton(String(localized: "Copy image"), action: #selector(copyImageTapped)))
        actions.addArrangedSubview(makeButton(String(localized: "Save…"), action: #selector(saveTapped)))
        actions.addArrangedSubview(makeButton(String(localized: "Close"), action: #selector(closeTapped)))

        rows.addArrangedSubview(tools)
        rows.addArrangedSubview(actions)

        bar.addSubview(rows)
        NSLayoutConstraint.activate([
            rows.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            rows.trailingAnchor.constraint(lessThanOrEqualTo: bar.trailingAnchor),
            rows.topAnchor.constraint(equalTo: bar.topAnchor),
            rows.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
        ])
        return bar
    }

    private func iconButton(_ symbol: String, tooltip: String, action: Selector, key: String) -> NSButton {
        let button = NSButton()
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.toolTip = tooltip
        button.bezelStyle = .texturedRounded
        button.setButtonType(.toggle)
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 30).isActive = true
        button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        toolButtons[key] = button
        return button
    }

    private func separator() -> NSView {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        box.heightAnchor.constraint(equalToConstant: 18).isActive = true
        return box
    }

    private func makeButton(_ title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .small
        return button
    }

    private func refreshToolButtons() {
        toolButtons["select"]?.state = mode == .selectingText ? .on : .off
        toolButtons["object"]?.state = mode == .selectingObject ? .on : .off
        for tool in AnnotationTool.allCases {
            let isActive: Bool
            if case .annotating(let current) = mode, current == tool {
                isActive = true
            } else {
                isActive = false
            }
            toolButtons[tool.rawValue]?.state = isActive ? .on : .off
        }
    }

    @objc private func selectTextTapped() {
        mode = .selectingText
        applyMode()
    }

    @objc private func selectObjectTapped() {
        mode = .selectingObject
        applyMode()
    }

    @objc private func toolTapped(_ sender: NSButton) {
        let all = AnnotationTool.allCases
        guard sender.tag >= 0, sender.tag < all.count else { return }
        let tool = all[sender.tag]
        mode = .annotating(tool)
        canvas?.tool = tool
        canvas?.color = color
        canvas?.lineWidth = lineWidth
        applyMode()
    }

    @objc private func colorChanged(_ sender: NSColorWell) {
        color = sender.color
        canvas?.color = color
        // Recolouring a selected shape is what the user just asked for.
        if let selected = canvas?.selectedAnnotation,
           let index = annotations.firstIndex(where: { $0.id == selected.id }) {
            undoStack.append(annotations)
            redoStack.removeAll()
            annotations[index].color = sender.color
            canvas?.annotations = annotations
            refreshUndoButtons()
        }
    }

    @objc private func widthChanged(_ sender: NSSlider) {
        lineWidth = CGFloat(sender.doubleValue)
        canvas?.lineWidth = lineWidth
        if let selected = canvas?.selectedAnnotation,
           let index = annotations.firstIndex(where: { $0.id == selected.id }) {
            undoStack.append(annotations)
            redoStack.removeAll()
            if annotations[index].tool == .text {
                annotations[index].fontSize = AnnotationRenderer.maxTextSize(for: lineWidth)
            } else {
                annotations[index].lineWidth = lineWidth
            }
            canvas?.annotations = annotations
            refreshUndoButtons()
        }
    }

    @objc private func clearAllTapped() {
        guard !annotations.isEmpty else { return }
        undoStack.append(annotations)
        redoStack.removeAll()
        annotations = []
        canvas?.annotations = []
        canvas?.clearSelection()
        refreshUndoButtons()
    }

    @objc private func undoTapped() { undo() }
    @objc private func redoTapped() { redo() }

    @objc private func copyTextTapped() {
        guard let copyLayer else { return }
        if copyLayer.hasSelection {
            copyLayer.copySelection()
        } else {
            copyLayer.selectAll()
            copyLayer.copySelection()
        }
    }

    @objc private func copyImageTapped() {
        guard let exported = renderExport() else {
            onFeedback?(.failed(String(localized: "Could not encode the image")))
            return
        }
        let rep = NSBitmapImageRep(cgImage: exported)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            onFeedback?(.failed(String(localized: "Could not encode the image")))
            return
        }
        guard ClipboardWriter.writeData(data, type: .png) else {
            onFeedback?(.failed(String(localized: "Could not copy to clipboard")))
            return
        }
        onFeedback?(.copiedImage)
    }

    @objc private func saveTapped() {
        guard let exported = renderExport() else { return }
        let save = NSSavePanel()
        save.allowedContentTypes = [.png]
        save.nameFieldStringValue = Self.defaultFileName()
        save.level = .modalPanel
        panel?.level = .normal
        let previous = panel
        save.begin { [weak self] response in
            previous?.level = .statusBar
            guard let self, response == .OK, let url = save.url else { return }
            let rep = NSBitmapImageRep(cgImage: exported)
            guard let data = rep.representation(using: .png, properties: [:]) else {
                self.onFeedback?(.failed(String(localized: "Could not encode the image")))
                return
            }
            do {
                try data.write(to: url)
            } catch {
                // Keep the panel and annotations alive so the user can retry another destination.
                self.onFeedback?(.failed(String(localized: "Failed to save image: \(error.localizedDescription)")))
                return
            }
            self.onFeedback?(.saved)
            self.dismiss()
        }
    }

    @objc private func closeTapped() {
        close()
    }

    /// The shot with its annotations flattened, at the image's own resolution.
    private func renderExport() -> CGImage? {
        guard let shot else { return nil }
        guard !annotations.isEmpty else { return shot }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: shot.width, height: shot.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(shot, in: CGRect(x: 0, y: 0, width: shot.width, height: shot.height))
        for annotation in annotations {
            AnnotationRenderer.draw(annotation, in: context, image: shot, imageHeight: CGFloat(shot.height))
        }
        return context.makeImage()
    }

    private static func defaultFileName() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return formatter.string(from: Date()) + ".png"
    }
}

/// The tool strip doubles as the window's title bar: dragging its empty area moves the panel.
private final class DraggableToolbar: NSVisualEffectView {
    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

/// Borderless panel that still takes the keyboard.
private final class CapturePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
