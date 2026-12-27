import AppKit

/// The editing surface: the shot, the annotations drawn over it, and the live drag in progress.
///
/// Everything is stored in image pixels, so the canvas scale and the export are the same drawing.
final class AnnotationCanvasView: NSView {
    var image: CGImage? { didSet { needsDisplay = true } }
    var annotations: [Annotation] = [] { didSet { needsDisplay = true } }

    /// When false the canvas only shows the picture; clicks fall through to the layer above.
    var isEditingEnabled = true
    var tool: AnnotationTool = .rectangle { didSet { needsDisplay = true } }
    var color: NSColor = .systemRed
    var lineWidth: CGFloat = 4

    /// Called when a new annotation is finished, so the controller can push it onto the undo stack.
    var onCommit: ((Annotation) -> Void)?
    /// Called when an existing annotation was moved or edited, with the whole new list.
    var onChange: (([Annotation]) -> Void)?
    /// Called when the selected annotation changes, so the toolbar can follow it.
    var onSelectionChange: ((Annotation?) -> Void)?

    /// Text rows of the shot, used as guides when a label is moved near them.
    var snapLines: [CGRect] = []
    /// Picking and moving existing shapes instead of drawing new ones.
    var isObjectSelecting = false { didSet { needsDisplay = true } }

    private(set) var selectedID: UUID? {
        didSet { needsDisplay = true }
    }

    var selectedAnnotation: Annotation? {
        annotations.first { $0.id == selectedID }
    }

    func clearSelection() {
        selectedID = nil
        needsDisplay = true
    }

    /// Removes the selected shape. Returns true when something was deleted.
    func deleteSelection() -> Bool {
        // While typing, Delete belongs to the text field; cancelling here would lose the edit.
        if textField != nil { return false }
        guard let id = selectedID,
              let index = annotations.firstIndex(where: { $0.id == id }) else { return false }
        annotations.remove(at: index)
        selectedID = nil
        onSelectionChange?(nil)
        onChange?(annotations)
        needsDisplay = true
        return true
    }

    /// Whether a text field is open on the canvas.
    var isEditingText: Bool { textField != nil }

    func cancelTextEditing() {
        textField?.removeFromSuperview()
        textField = nil
        textAnchor = nil
        editingAnnotationID = nil
        window?.makeFirstResponder(self)
    }

    private var dragging: (id: UUID, start: CGPoint, original: [CGPoint])?

    private var current: Annotation?
    private var textField: NSTextField?
    private var textAnchor: CGPoint?
    private var editingAnnotationID: UUID?

    override var isFlipped: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var imageSize: CGSize {
        CGSize(width: image?.width ?? 1, height: image?.height ?? 1)
    }

    /// View point → image pixels (top-left origin).
    private func pixelPoint(_ viewPoint: CGPoint) -> CGPoint {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        return CGPoint(
            x: viewPoint.x * imageSize.width / bounds.width,
            y: (bounds.height - viewPoint.y) * imageSize.height / bounds.height
        )
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        if let image {
            context.saveGState()
            context.interpolationQuality = .high
            context.draw(image, in: bounds)
            context.restoreGState()
        }

        // Annotations live in image pixels; scale them into this view. The renderer flips y itself,
        // so the same call works here and in the bitmap export.
        context.saveGState()
        context.scaleBy(x: bounds.width / imageSize.width, y: bounds.height / imageSize.height)
        for annotation in annotations {
            AnnotationRenderer.draw(annotation, in: context, image: image, imageHeight: imageSize.height)
        }
        if let current {
            AnnotationRenderer.draw(current, in: context, image: image, imageHeight: imageSize.height)
        }
        context.restoreGState()

        // Selection outline for the shape being edited.
        if let selected = selectedAnnotation {
            let box = selected.tool == .text ? textBox(for: selected) : selected.bounds
            context.setStrokeColor(NSColor.controlAccentColor.cgColor)
            context.setLineWidth(1)
            context.setLineDash(phase: 0, lengths: [4, 3])
            context.stroke(box)
            context.setLineDash(phase: 0, lengths: [])
        }

        // A hairline so the canvas edge is visible against the screen behind it.
        context.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor)
        context.setLineWidth(1)
        context.stroke(bounds.insetBy(dx: 0.5, dy: 0.5))
    }

    // MARK: - Mouse

    override func hitTest(_ point: NSPoint) -> NSView? {
        isEditingEnabled ? super.hitTest(point) : nil
    }

    /// The shape under `point`, topmost first. Text also answers slightly outside its box, because
    /// a label's measured width is narrower than its visible run.
    private func annotation(at point: CGPoint) -> Annotation? {
        var nearest: (annotation: Annotation, distance: CGFloat)?
        for annotation in annotations.reversed() {
            let box: CGRect
            switch annotation.tool {
            case .text:
                box = textBox(for: annotation)
            default:
                box = annotation.bounds.insetBy(dx: -8, dy: -8)
            }
            if box.contains(point) { return annotation }

            if annotation.tool == .text {
                let dx = max(box.minX - point.x, 0, point.x - box.maxX)
                let dy = max(box.minY - point.y, 0, point.y - box.maxY)
                let distance = (dx * dx + dy * dy).squareRoot()
                let reach = max(12, annotation.fontSize ?? 24)
                if distance < reach, nearest == nil || distance < nearest!.distance {
                    nearest = (annotation, distance)
                }
            }
        }
        return nearest?.annotation
    }

    /// The on-image box a text annotation occupies.
    private func textBox(for annotation: Annotation) -> CGRect {
        let size = annotation.fontSize ?? AnnotationRenderer.maxTextSize(for: annotation.lineWidth)
        let font = NSFont.systemFont(ofSize: size, weight: .semibold)
        let string = NSAttributedString(string: annotation.text, attributes: [.font: font])
        let measured = string.size()
        guard let origin = annotation.points.first else { return .zero }
        return CGRect(x: origin.x, y: origin.y, width: max(8, measured.width), height: max(8, measured.height))
    }

    override func mouseDown(with event: NSEvent) {
        guard isEditingEnabled else { return }
        window?.makeFirstResponder(self)
        let point = pixelPoint(convert(event.locationInWindow, from: nil))

        if isObjectSelecting {
            if let hit = self.annotation(at: point) {
                selectedID = hit.id
                onSelectionChange?(hit)
                if event.clickCount >= 2, hit.tool == .text, let origin = hit.points.first {
                    beginTextEditing(at: origin, editing: hit)
                    return
                }
                dragging = (hit.id, point, hit.points)
            } else {
                selectedID = nil
                onSelectionChange?(nil)
            }
            needsDisplay = true
            return
        }

        if tool == .text {
            beginTextEditing(at: point)
            return
        }

        current = Annotation(tool: tool, points: [point], color: color, lineWidth: lineWidth)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        if let drag = dragging,
           let index = annotations.firstIndex(where: { $0.id == drag.id }) {
            let point = pixelPoint(convert(event.locationInWindow, from: nil))
            let dx = point.x - drag.start.x
            let dy = point.y - drag.start.y
            var moved = drag.original.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
            if annotations[index].tool == .text {
                moved = snap(moved, size: textBox(for: annotations[index]).size)
            }
            annotations[index].points = moved
            needsDisplay = true
            return
        }

        guard var current else { return }
        let point = pixelPoint(convert(event.locationInWindow, from: nil))
        switch current.tool {
        case .freehand:
            current.points.append(point)
        default:
            if current.points.count == 1 {
                current.points.append(point)
            } else {
                current.points[current.points.count - 1] = point
            }
        }
        self.current = current
        needsDisplay = true
    }

    // MARK: - Inline text

    /// Photoshop-style: a field appears where the click landed and grows as you type.
    private func beginTextEditing(at pixelPoint: CGPoint, editing existing: Annotation? = nil) {
        commitTextEditing()
        editingAnnotationID = existing?.id
        guard bounds.width > 0, bounds.height > 0 else { return }
        let scaleX = bounds.width / imageSize.width
        let scaleY = bounds.height / imageSize.height
        let viewTopLeft = CGPoint(x: pixelPoint.x * scaleX, y: bounds.height - pixelPoint.y * scaleY)

        let fontSize = max(12, lineWidth * 6)
        let height = fontSize * 1.6
        let field = NSTextField(frame: CGRect(
            x: viewTopLeft.x,
            y: viewTopLeft.y - height,
            width: max(120, bounds.width - viewTopLeft.x - 8),
            height: height
        ))
        field.isBezeled = true
        field.bezelStyle = .squareBezel
        field.drawsBackground = true
        field.backgroundColor = NSColor.textBackgroundColor.withAlphaComponent(0.85)
        field.font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        field.textColor = color
        field.focusRingType = .none
        field.placeholderString = String(localized: "Type here, press Return")
        if let existing {
            field.stringValue = existing.text
            field.font = NSFont.systemFont(ofSize: existing.fontSize ?? AnnotationRenderer.maxTextSize(for: existing.lineWidth), weight: .semibold)
        }
        field.target = self
        field.action = #selector(commitTextEditing)
        addSubview(field)
        textField = field
        textAnchor = pixelPoint
        window?.makeFirstResponder(field)
    }

    @objc func commitTextEditing() {
        guard let field = textField, let anchor = textAnchor else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        field.removeFromSuperview()
        textField = nil
        textAnchor = nil
        guard !text.isEmpty else { return }
        if let id = editingAnnotationID,
           let index = annotations.firstIndex(where: { $0.id == id }) {
            annotations[index].text = text
            onChange?(annotations)
            editingAnnotationID = nil
            return
        }
        editingAnnotationID = nil
        var annotation = Annotation(
            tool: .text,
            points: [anchor],
            color: color,
            lineWidth: lineWidth,
            text: text,
            fontSize: max(12, lineWidth * 6)
        )
        onCommit?(annotation)
    }

    /// Nudges a moved label onto a nearby text row or edge, so it lines up with the page.
    private func snap(_ points: [CGPoint], size: CGSize) -> [CGPoint] {
        guard let first = points.first else { return points }
        let threshold: CGFloat = 8
        var box = CGRect(origin: first, size: size)

        var bestDX: CGFloat?
        var bestDY: CGFloat?
        for line in snapLines {
            // Left edges line up.
            if abs(line.minX - box.minX) < threshold, abs(line.minX - box.minX) < abs(bestDX ?? threshold) {
                bestDX = line.minX - box.minX
            }
            // Baselines line up: compare the guide's bottom with the label's bottom.
            let dy = line.maxY - box.maxY
            if abs(dy) < threshold, abs(dy) < abs(bestDY ?? threshold) {
                bestDY = dy
            }
        }
        if let bestDX { box.origin.x += bestDX }
        if let bestDY { box.origin.y += bestDY }
        return [box.origin] + points.dropFirst().map {
            CGPoint(x: $0.x + (box.origin.x - first.x), y: $0.y + (box.origin.y - first.y))
        }
    }

    override func mouseUp(with event: NSEvent) {
        if let drag = dragging {
            dragging = nil
            if let index = annotations.firstIndex(where: { $0.id == drag.id }),
               annotations[index].points != drag.original {
                onChange?(annotations)
            }
            needsDisplay = true
            return
        }
        guard let finished = current else { return }
        current = nil
        // A click without a drag is not a shape.
        if finished.points.count > 1 {
            onCommit?(finished)
        }
        needsDisplay = true
    }
}
