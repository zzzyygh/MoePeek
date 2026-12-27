import AppKit

/// Character selection over the painted translation, the way a text editor behaves:
/// drag to select a range, double-click for a word, ⌘A for everything, ⌘C to copy.
///
/// The image is a bitmap, so the layer keeps a box for every painted character and resolves the
/// pointer against them; the selected characters are copied in reading order.
final class OverlayCopyLayer: NSView {
    /// Where each translation landed, in image pixels with a top-left origin.
    var spans: [InPlaceTranslationRenderer.Span] = [] {
        didSet {
            selection = nil
            anchorOrder = nil
            needsDisplay = true
        }
    }
    /// Pixel size of the image currently shown.
    var imagePixelSize: CGSize = .zero
    var onCopy: ((String) -> Void)?
    var onCopyFailed: (() -> Void)?
    /// Called on Esc when there is nothing selected to clear.
    var onEscape: (() -> Void)?

    private var anchorOrder: Int?
    private var selection: ClosedRange<Int>?

    /// Whether a range is currently selected.
    var hasSelection: Bool { selection != nil }
    private var isDragging = false

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: - Character geometry

    /// Every painted character with the span it belongs to, in reading order.
    private var allCharacters: [(span: Int, character: InPlaceTranslationRenderer.CharacterBox)] {
        spans.enumerated().flatMap { index, span in
            span.characters.map { (index, $0) }
        }
    }

    private func imagePoint(from viewPoint: CGPoint) -> CGPoint {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        return CGPoint(
            x: viewPoint.x * imagePixelSize.width / bounds.width,
            y: viewPoint.y * imagePixelSize.height / bounds.height
        )
    }

    /// The character nearest `point` (image pixels): inside it first, else the closest by distance.
    private func nearestCharacter(to point: CGPoint) -> InPlaceTranslationRenderer.CharacterBox? {
        var best: InPlaceTranslationRenderer.CharacterBox?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for item in allCharacters {
            let box = item.character.box
            if box.contains(point) { return item.character }
            let dx = max(box.minX - point.x, 0, point.x - box.maxX)
            let dy = max(box.minY - point.y, 0, point.y - box.maxY)
            let distance = dx * dx + dy * dy
            if distance < bestDistance {
                bestDistance = distance
                best = item.character
            }
        }
        // Nothing nearby: treat as no hit, so a stray click does not jump the caret across the page.
        let reach = max(24, imagePixelSize.height * 0.05)
        if bestDistance.squareRoot() > reach { return nil }
        return best
    }

    // MARK: - Copying

    private func selectedText() -> String {
        guard let selection else { return "" }
        let picked = allCharacters
            .filter { selection.contains($0.character.order) }
            .sorted { $0.character.order < $1.character.order }
        var output = ""
        var lastSpan = -1
        var lastLine = -1
        for item in picked {
            if item.span != lastSpan || item.character.line != lastLine {
                if !output.isEmpty { output += "\n" }
            }
            output += item.character.text
            lastSpan = item.span
            lastLine = item.character.line
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    func copySelection() -> Bool {
        let text = selectedText()
        guard !text.isEmpty else { return false }
        guard ClipboardWriter.writeString(text) else {
            onCopyFailed?()
            return false
        }
        NSSound(named: "Pop")?.play()
        onCopy?(text)
        return true
    }

    func selectAll() {
        guard let first = allCharacters.first?.character.order,
              let last = allCharacters.last?.character.order else { return }
        selection = first...last
        needsDisplay = true
    }

    // MARK: - Mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = imagePoint(from: convert(event.locationInWindow, from: nil))
        guard let character = nearestCharacter(to: point) else {
            selection = nil
            anchorOrder = nil
            needsDisplay = true
            return
        }
        if event.clickCount >= 2 {
            selectWord(around: character)
            return
        }
        anchorOrder = character.order
        selection = character.order...character.order
        isDragging = true
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging, let anchor = anchorOrder else { return }
        let point = imagePoint(from: convert(event.locationInWindow, from: nil))
        guard let character = nearestCharacter(to: point) else { return }
        selection = min(anchor, character.order)...max(anchor, character.order)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        // A plain click just places the caret; a drag copies what it covered.
        if let selection, selection.lowerBound != selection.upperBound {
            copySelection()
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "c" {
            copySelection()
            return
        }
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "a" {
            selectAll()
            return
        }
        if event.keyCode == 53 {   // Esc
            if selection != nil {
                selection = nil
                anchorOrder = nil
                needsDisplay = true
            } else {
                onEscape?()
            }
            return
        }
        super.keyDown(with: event)
    }

    // MARK: - Words

    /// Expands to the run of non-space characters around `character`.
    private func selectWord(around character: InPlaceTranslationRenderer.CharacterBox) {
        let items = allCharacters.sorted { $0.character.order < $1.character.order }
        guard let index = items.firstIndex(where: { $0.character.order == character.order }) else { return }
        let spanIndex = items[index].span

        func isBoundary(_ text: String) -> Bool {
            text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || text.rangeOfCharacter(from: .punctuationCharacters) != nil
        }

        var lower = index
        while lower > 0, items[lower - 1].span == spanIndex, !isBoundary(items[lower - 1].character.text) { lower -= 1 }
        var upper = index
        while upper + 1 < items.count, items[upper + 1].span == spanIndex, !isBoundary(items[upper + 1].character.text) { upper += 1 }
        selection = items[lower].character.order...items[upper].character.order
        anchorOrder = selection?.lowerBound
        needsDisplay = true
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let selection, bounds.width > 0, bounds.height > 0 else { return }
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let scaleX = bounds.width / max(imagePixelSize.width, 1)
        let scaleY = bounds.height / max(imagePixelSize.height, 1)

        context.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.28).cgColor)
        for item in allCharacters where selection.contains(item.character.order) {
            let box = item.character.box
            let rect = CGRect(
                x: box.minX * scaleX,
                y: box.minY * scaleY,
                width: max(box.width * scaleX, 1),
                height: max(box.height * scaleY, 1)
            )
            context.fill(rect)
        }
    }
}
