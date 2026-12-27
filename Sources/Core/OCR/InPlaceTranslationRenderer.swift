import CoreGraphics
import CoreText
import Foundation

// MARK: - Input model

/// One recognized source line, in image pixels with a top-left origin.
struct OverlaySourceLine: Sendable, Equatable {
    var text: String
    var box: CGRect
}

/// A piece of text translated as one: a paragraph whose lines wrap into each other,
/// or a line on its own (a label, a heading, a list item).
struct OverlayRenderUnit: Sendable, Equatable {
    /// The source lines it covers, in reading order.
    var lines: [OverlaySourceLine]
    /// Top-to-bottom translations; more than one only when comparing providers.
    var translations: [String]
}

// MARK: - Renderer

/// Paints translations back onto the screenshot the way Live Text's translation does:
/// every source line is covered with **its own measured background**, and the translation
/// is laid out at the original ink's size, position and alignment.
///
/// This file is deliberately self-contained (CoreGraphics + CoreText only) so the exact
/// rendering code can be compiled and rendered offscreen by a standalone preview tool.
enum InPlaceTranslationRenderer {

    /// One painted character and where it landed, in image pixels with a top-left origin.
    struct CharacterBox: Sendable, Equatable {
        var text: String
        var box: CGRect
        /// Position in reading order across the whole picture, for range selection.
        var order: Int
        /// Line within its span, so copied text breaks where the original line did.
        var line: Int
    }

    /// One painted translation and the box it occupies, in image pixels with a top-left origin.
    struct Span: Sendable, Equatable {
        var text: String
        var box: CGRect
        /// Every character of the painted text, so a drag can select part of it like a text editor.
        var characters: [CharacterBox]
    }

    /// The painted image plus where each translation landed, so a region of the result can be copied.
    struct Rendering: @unchecked Sendable {
        var image: CGImage
        var spans: [Span]
    }

    /// Character boxes for a line already on the image (an OCR line of the original text).
    ///
    /// Vision reports one box per line and the text inside it; the type size is inferred from the
    /// box's width, and the characters are laid out with that size so a drag can select letters.
    static func characterBoxes(
        text: String,
        box: CGRect,
        isCJK: Bool,
        startingOrder: Int
    ) -> [CharacterBox] {
        guard !text.isEmpty, box.width > 1, box.height > 1 else { return [] }
        let size = typeSize(of: OverlaySourceLine(text: text, box: box))
        let font = font(size: size, bold: false, isCJK: isCJK)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
        ])
        let line = CTLineCreateWithAttributedString(attributed)
        let lineWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        // Center the measured line in Vision's box: its box starts a little before the ink.
        let originX = box.minX + max(0, (box.width - lineWidth) / 2)

        var result: [CharacterBox] = []
        var order = startingOrder
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(after: index)
            let character = String(text[index..<next])
            defer { index = next; order += 1 }
            if character == "\n" || character == "\r" { continue }
            // Core Text offsets are UTF-16 indices; keep surrogate pairs / ZWJ clusters whole.
            let range = NSRange(index..<next, in: text)
            let start = CTLineGetOffsetForStringIndex(line, range.location, nil)
            let end = CTLineGetOffsetForStringIndex(line, range.location + range.length, nil)
            guard end > start else { continue }
            result.append(CharacterBox(
                text: character,
                box: CGRect(
                    x: originX + start,
                    y: box.minY,
                    width: end - start,
                    height: box.height
                ),
                order: order,
                line: 0
            ))
        }
        return result
    }

    /// The smallest a translation is drawn, as a share of the original size.
    static let minimumScale: CGFloat = 0.7

    /// Renders `units` over `image`. `scale` is the image's pixels per point (2 for a Retina capture),
    /// used to turn the readable floor (12 pt, 13 pt for CJK) into pixels.
    /// Returns nil only when no bitmap could be made.
    static func render(
        image: CGImage,
        units: [OverlayRenderUnit],
        isCJKTarget: Bool,
        scale: CGFloat = 2
    ) -> Rendering? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let data = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = OverlayPixels(
            base: data.assumingMemoryBound(to: UInt8.self),
            width: width,
            height: height,
            bytesPerRow: context.bytesPerRow
        )

        // Flatten, remembering the span each unit contributed (a unit may lose a degenerate line).
        var lines: [OverlaySourceLine] = []
        var lineSpans: [Range<Int>] = []
        lineSpans.reserveCapacity(units.count)
        for unit in units {
            let start = lines.count
            for line in unit.lines where line.box.width > 1 && line.box.height > 1 {
                lines.append(line)
            }
            lineSpans.append(start..<lines.count)
        }
        // Nothing to paint: the caller keeps the original image.
        guard !lines.isEmpty else { return nil }

        let sizes = harmonized(lines.map { typeSize(of: $0) }, boxes: lines.map(\.box))
        let lefts = columnLefts(lines.map(\.box), sizes: sizes, edges: lines.map { inkLeft(of: $0.box, in: pixels) ?? $0.box.minX })
        let bodySize = median(sizes) ?? 0
        let floorSize = readableFloor(isCJK: isCJKTarget, scale: scale, sizes: sizes)
        let aligns = alignments(lines.map(\.box), sizes: sizes)
        let widens = !isCJKTarget

        // Per unit: measure colors and available room while every pixel is still the original.
        struct Prepared {
            var unitIndex: Int
            var lineRange: Range<Int>
            var colors: [OverlayLineColors]
            var room: CGFloat
            var below: CGFloat
            var size: CGFloat
            var bold: Bool
            var alignment: Alignment
            var minimumScale: CGFloat
            /// A bullet read as text, drawn again in front of the translation.
            var bullet: String?
        }

        var prepared: [Prepared] = []
        for (unitIndex, unit) in units.enumerated() {
            let range = lineSpans[unitIndex]
            guard !range.isEmpty else { continue }
            let translations = unit.translations.filter { !$0.isEmpty }
            guard !translations.isEmpty else { continue }
            // Skip when the translation is the source text unchanged.
            let joined = range.map { lines[$0].text }.joined(separator: " ")
            if translations.count == 1, translations[0].trimmingCharacters(in: .whitespacesAndNewlines) == joined {
                continue
            }

            var colors: [OverlayLineColors] = []
            colors.reserveCapacity(range.count)
            for index in range { colors.append(OverlayLineColors(pixels: pixels, box: lines[index].box)) }

            let box = range.dropFirst().reduce(lines[range.lowerBound].box) { $0.union(lines[$1].box) }
            let members = Set(range)
            let others = lines.indices.filter { !members.contains($0) }.map { lines[$0].box }

            // Centered or right-aligned lines keep their place; only flush-left text runs on rightwards.
            let allCentered = range.allSatisfy { aligns[$0] == .center }
            let alignment: Alignment = allCentered ? .center : aligns[range.lowerBound]

            var allowedRoom = box.width
            if alignment == .left, range.count == 1 || widens {
                var reach = InPlaceTranslationRenderer.room(for: box, beside: others, imageWidth: CGFloat(width))
                // A heading or a label runs on a little into the space beside it, not across the page.
                if range.count == 1 {
                    reach = min(reach, box.width * 1.35)
                }
                allowedRoom = clear(reach, beside: box, of: colors[0].paper, in: pixels)
            }
            let lastLineHeight = lines[range.upperBound - 1].box.height
            let below = widens
                ? blankBelow(box, lineHeight: lastLineHeight, width: allowedRoom, beside: others, of: colors[colors.count - 1].paper, in: pixels)
                : 0
            let size = median(range.map { sizes[$0] }) ?? box.height
            // A heading: a third larger than the body or more.
            let bold = range.count <= 2 && size >= bodySize * 1.3
            let minimum = floorSize.map { max(minimumScale, min(1, $0 / size)) } ?? minimumScale

            // A list item's bullet was painted over with its line: it comes back in front of the
            // translation, which is typeset after it.
            let bullet = Self.bulletPrefix(of: lines[range.lowerBound].text)
            prepared.append(Prepared(
                unitIndex: unitIndex, lineRange: range, colors: colors, room: allowedRoom, below: below,
                size: size, bold: bold, alignment: alignment, minimumScale: minimum, bullet: bullet
            ))
        }

        // Erase: per line, its own background, a little past the box for descenders and accents,
        // but never into a line that stays.
        let erased = Set(prepared.flatMap { $0.lineRange })
        let kept = lines.indices.filter { !erased.contains($0) }.map { lines[$0].box }
        let bounds = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        func flipped(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: CGFloat(height) - rect.maxY, width: rect.width, height: rect.height)
        }

        for item in prepared {
            for (offset, lineIndex) in item.lineRange.enumerated() {
                context.setFillColor(item.colors[offset].background)
                context.fill(flipped(erasure(of: lines[lineIndex].box, keeping: kept).intersection(bounds)))
            }
        }

        // Lay out and draw.
        var spans: [Span] = []
        var characterOrder = 0
        for item in prepared {
            let unit = units[item.unitIndex]
            let translations = unit.translations.filter { !$0.isEmpty }
            var box = item.lineRange.dropFirst().reduce(lines[item.lineRange.lowerBound].box) { $0.union(lines[$1].box) }
            // Place on the ink, not on a Vision box that is too tall for its text.
            let inkedRows = item.colors.compactMap(\.inkRows)
            if let top = inkedRows.map(\.lowerBound).min(), let bottom = inkedRows.map(\.upperBound).max(), bottom > top {
                box = CGRect(x: box.minX, y: top, width: box.width, height: bottom - top)
            }
            if item.alignment == .left {
                let left = lefts[item.lineRange.lowerBound]
                box = CGRect(x: left, y: box.minY, width: max(1, box.maxX - left), height: box.height)
            }

            let members = item.lineRange.map { lines[$0] }
            // Several providers are stacked in equal slots of the unit's height.
            let slotCount = translations.count
            let slotHeight = box.height / CGFloat(slotCount)
            for (slot, translation) in translations.enumerated() {
                let drawnText = item.bullet.map { $0 + " " + translation } ?? translation
                let slotBox = CGRect(
                    x: box.minX,
                    y: box.minY + CGFloat(slot) * slotHeight,
                    width: box.width,
                    height: slotHeight
                )
                let layout = self.layout(
                    drawnText,
                    box: slotBox,
                    room: item.room,
                    members: members,
                    size: item.size / CGFloat(max(1, slotCount)),
                    bold: item.bold,
                    isCJK: isCJKTarget,
                    color: item.colors[0].ink,
                    minimumScale: slotCount > 1 ? 0.4 : item.minimumScale,
                    widens: widens,
                    below: item.below / CGFloat(max(1, slotCount))
                )
                var characters: [CharacterBox] = []
                context.saveGState()
                context.textMatrix = .identity
                for (lineIndex, pair) in zip(layout.lines.indices, zip(layout.lines, layout.origins)) {
                    let (line, origin) = pair
                    let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                    let x: CGFloat
                    if ink.isNull || ink.isEmpty {
                        x = origin.x
                    } else {
                        switch item.alignment {
                        case .left: x = slotBox.minX - ink.minX
                        case .center: x = slotBox.midX - ink.midX
                        case .right: x = slotBox.maxX - ink.maxX
                        }
                    }
                    var ascent: CGFloat = 0
                    var descent: CGFloat = 0
                    var leading: CGFloat = 0
                    CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
                    // Per-character boxes come from the line's own offsets, so a drag can land
                    // between two characters rather than between two lines.
                    let range = CTLineGetStringRange(line)
                    if range.location >= 0, range.length > 0,
                       let swiftRange = Range(NSRange(location: range.location, length: range.length), in: drawnText) {
                        var index = swiftRange.lowerBound
                        while index < swiftRange.upperBound {
                            let next = drawnText.index(after: index)
                            let character = String(drawnText[index..<next])
                            defer { index = next }
                            // Spaces keep their width and take part in selection; zero-width glyphs do not.
                            if character == "\n" || character == "\r" { continue }
                            let utf16Range = NSRange(index..<next, in: drawnText)
                            let start = CTLineGetOffsetForStringIndex(line, utf16Range.location, nil)
                            let end = CTLineGetOffsetForStringIndex(line, utf16Range.location + utf16Range.length, nil)
                            guard end > start else { continue }
                            characters.append(CharacterBox(
                                text: character,
                                box: CGRect(
                                    x: x + start,
                                    y: origin.y - ascent,
                                    width: end - start,
                                    height: ascent + descent
                                ),
                                order: characterOrder,
                                line: lineIndex
                            ))
                            characterOrder += 1
                        }
                    }
                    context.textPosition = CGPoint(x: x, y: CGFloat(height) - origin.y)
                    CTLineDraw(line, context)
                }
                context.restoreGState()
                spans.append(Span(text: translation, box: slotBox, characters: characters))
            }
        }

        guard let rendered = context.makeImage() else { return nil }
        return Rendering(image: rendered, spans: spans)
    }

    /// The bullet a line starts on, when it was read as text rather than recognized as a bullet.
    static func bulletPrefix(of text: String) -> String? {
        guard let first = text.first else { return nil }
        return "•·◦▪▫‣⁃".contains(first) ? String(first) : nil
    }

    // MARK: - Alignment

    enum Alignment: Equatable {
        case left, center, right
    }

    /// Reads alignment from how a block's lines agree, as SnowAir does: a block is lines one under the
    /// next whose spans overlap; edges and middles within 3% of its width go together.
    static func alignments(_ boxes: [CGRect], sizes: [CGFloat]) -> [Alignment] {
        var sets = LineClusters(count: boxes.count)
        for a in boxes.indices {
            for b in boxes.indices where b > a {
                let size = max(min(sizes[a], sizes[b]), 1)
                let gap = max(boxes[a].minY - boxes[b].maxY, boxes[b].minY - boxes[a].maxY)
                let overlap = min(boxes[a].maxX, boxes[b].maxX) - max(boxes[a].minX, boxes[b].minX)
                if gap < size * 1.5, overlap > 0 { sets.join(a, b) }
            }
        }
        var result = Array(repeating: Alignment.left, count: boxes.count)
        for members in sets.groups where members.count >= 2 {
            let block = members.dropFirst().reduce(boxes[members[0]]) { $0.union(boxes[$1]) }
            let width = block.width
            let tolerance = max(2, width * 0.03)

            func shared(_ value: (CGRect) -> CGFloat) -> [Int: Int] {
                var groups: [(value: CGFloat, members: [Int])] = []
                for member in members {
                    let v = value(boxes[member])
                    if let index = groups.firstIndex(where: { abs($0.value - v) <= tolerance }) {
                        groups[index].members.append(member)
                    } else {
                        groups.append((v, [member]))
                    }
                }
                var counts: [Int: Int] = [:]
                for group in groups { for member in group.members { counts[member] = group.members.count } }
                return counts
            }

            let lefts = shared(\.minX), rights = shared(\.maxX), middles = shared(\.midX)
            let largest = { (counts: [Int: Int]) in counts.values.max() ?? 0 }
            let leftInset = median(members.map { boxes[$0].minX - block.minX }) ?? 0
            let rightInset = median(members.map { block.maxX - boxes[$0].maxX }) ?? 0
            let inset = max(3, width * 0.06)
            let centered = largest(middles) >= 2 && largest(middles) > largest(lefts) && largest(middles) > largest(rights)
                && leftInset > inset && rightInset > inset && abs(leftInset - rightInset) <= max(width * 0.1, 6)
            for member in members {
                let box = boxes[member]
                if centered {
                    result[member] = .center
                } else if lefts[member, default: 1] >= 2 {
                    result[member] = .left
                } else if rights[member, default: 1] >= 2 || (block.maxX - box.maxX <= max(3, width * 0.05) && box.width < width * 0.85) {
                    result[member] = .right
                }
            }
        }
        return result
    }

    /// Each line's column's left edge, so lines that were flush stay flush
    /// (Vision's boxes start a few pixels apart on them).
    static func columnLefts(_ boxes: [CGRect], sizes: [CGFloat], edges: [CGFloat]? = nil) -> [CGFloat] {
        let edges = edges ?? boxes.map(\.minX)
        var columns = LineClusters(count: boxes.count)
        for a in boxes.indices {
            for b in boxes.indices where b > a {
                let size = min(sizes[a], sizes[b])
                let gap = max(boxes[a].minY - boxes[b].maxY, boxes[b].minY - boxes[a].maxY)
                if abs(boxes[a].minX - boxes[b].minX) <= size / 3, gap < size * 1.5 { columns.join(a, b) }
            }
        }
        var lefts = edges
        for members in columns.groups {
            guard let left = median(members.map { edges[$0] }) else { continue }
            for index in members { lefts[index] = left }
        }
        return lefts
    }

    /// The first column of ink in `box`, looked for within a line's height of its left edge.
    static func inkLeft(of box: CGRect, in pixels: OverlayPixels) -> CGFloat? {
        let outer = box.insetBy(dx: -2, dy: -2).integral
            .intersection(CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))
        guard !outer.isNull, outer.width >= 3, outer.height >= 3 else { return nil }
        let left = Int(outer.minX), right = Int(outer.maxX) - 1, top = Int(outer.minY), bottom = Int(outer.maxY) - 1
        let paper = borderPaper(left: left, right: right, top: top, bottom: bottom, in: pixels)
        let end = min(right, left + 1 + Int(box.height * 1.5))
        guard left + 1 < end else { return nil }
        for x in (left + 1)..<end {
            for y in (top + 1)..<bottom where OverlayLineColors.distance(pixels.rgb(x, y), paper) > OverlayLineColors.inkDistance {
                return CGFloat(x)
            }
        }
        return nil
    }

    private static func borderPaper(left: Int, right: Int, top: Int, bottom: Int, in pixels: OverlayPixels) -> (Int, Int, Int) {
        var border: [(Int, Int, Int)] = []
        border.reserveCapacity((right - left + bottom - top) * 2 + 4)
        for x in left...right { border.append(pixels.rgb(x, top)); border.append(pixels.rgb(x, bottom)) }
        for y in top...bottom { border.append(pixels.rgb(left, y)); border.append(pixels.rgb(right, y)) }
        return OverlayLineColors.medianRGB(border)
    }

    // MARK: - Size

    /// The type size of a line in pixels, from its width: Vision's box is as wide as the text set in the
    /// system font to within a couple of percent, while its height runs from 0.87 to 1.24 times the size.
    /// The height only bounds the result.
    static func typeSize(of line: OverlaySourceLine) -> CGFloat {
        let height = line.box.height
        let text = line.text
        func width(at points: CGFloat) -> CGFloat {
            let font = CTFontCreateUIFontForLanguage(.system, points, nil)
                ?? CTFontCreateWithName("Helvetica" as CFString, points, nil)
            let probe = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
            ]))
            return CGFloat(CTLineGetTypographicBounds(probe, nil, nil, nil))
        }
        let rough = width(at: 100)
        guard rough > 0, line.box.width > 0 else { return height * 0.95 }
        let guess = max(line.box.width / rough * 100, 4)
        let measured = width(at: guess)
        let size = measured > 0 ? guess * line.box.width / measured : guess
        return min(max(size, height * 0.6), height * 1.25)
    }

    /// Sizes made one where lines belong together: lines of a column or of a row within 15% of each
    /// other take their median, so a sidebar or a list does not look uneven.
    static func harmonized(_ sizes: [CGFloat], boxes: [CGRect]) -> [CGFloat] {
        var sets = LineClusters(count: sizes.count)
        for a in sizes.indices {
            for b in sizes.indices where b > a {
                let size = min(sizes[a], sizes[b])
                guard size > 0, max(sizes[a], sizes[b]) <= size * 1.15 else { continue }
                let (first, second) = (boxes[a], boxes[b])
                let verticalGap = max(first.minY - second.maxY, second.minY - first.maxY)
                let horizontalGap = max(first.minX - second.maxX, second.minX - first.maxX)
                let column = abs(first.minX - second.minX) <= size * 0.5 && verticalGap < size * 1.5
                let row = abs(first.midY - second.midY) <= size * 0.3 && horizontalGap < size * 12
                if column || row { sets.join(a, b) }
            }
        }
        var result = sizes
        for members in sets.groups {
            guard let middle = median(members.map { sizes[$0] }) else { continue }
            for index in members { result[index] = middle }
        }
        return result
    }

    /// The smallest size a translation is drawn at, in pixels: 12 pt on screen, 13 pt for CJK; nil when
    /// four fifths of the page's lines are already smaller (a page of small print stays as it is).
    static func readableFloor(isCJK: Bool, scale: CGFloat, sizes: [CGFloat]) -> CGFloat? {
        let floor = (isCJK ? 13 : 12) * max(scale, 1)
        guard !sizes.isEmpty else { return floor }
        let smaller = sizes.filter { $0 < floor }.count
        return Double(smaller) >= Double(sizes.count) * 0.8 ? nil : floor
    }

    private static func median(_ values: [CGFloat]) -> CGFloat? {
        guard !values.isEmpty else { return nil }
        return values.sorted()[values.count / 2]
    }

    // MARK: - Room

    /// What is painted over to hide a line: its box and a little more, but never into a line that stays.
    static func erasure(of box: CGRect, keeping kept: [CGRect]) -> CGRect {
        var top = box.minY - box.height * 0.30
        var bottom = box.maxY + box.height * 0.30
        for other in kept where other.minX < box.maxX && other.maxX > box.minX {
            if other.maxY <= box.minY + 1 { top = max(top, other.maxY) }
            if other.minY >= box.maxY - 1 { bottom = min(bottom, other.minY) }
        }
        let rect = CGRect(
            x: box.minX - 2,
            y: min(top, box.minY),
            width: box.width + 4,
            height: max(bottom, box.maxY) - min(top, box.minY)
        )
        return rect
    }

    /// How far right a unit's translation may run: to the next text on its row, or near the image's edge.
    static func room(for box: CGRect, beside others: [CGRect], imageWidth: CGFloat) -> CGFloat {
        let margin = box.height * 0.5
        let limit = others
            .filter { $0.minY < box.maxY && $0.maxY > box.minY && $0.minX >= box.maxX - 1 }
            .map { $0.minX - margin }
            .min() ?? (imageWidth - margin)
        return max(box.width, limit - box.minX)
    }

    /// `room`, or less: up to the first thing beside the line that is not its background,
    /// so a translation running on never covers an icon or a button's edge.
    static func clear(_ room: CGFloat, beside box: CGRect, of paper: (Int, Int, Int), in pixels: OverlayPixels) -> CGFloat {
        guard room > box.width else { return room }
        let top = max(0, Int(box.minY)), bottom = min(pixels.height, Int(box.maxY.rounded(.up)))
        let start = max(0, Int(box.maxX.rounded(.up)) + 3), end = min(pixels.width, Int((box.minX + room).rounded(.down)))
        guard top < bottom, start < end else { return box.width }
        for x in start..<end {
            for y in top..<bottom where OverlayLineColors.distance(pixels.rgb(x, y), paper) > OverlayLineColors.inkDistance {
                return max(box.width, CGFloat(x) - box.height * 0.5 - box.minX)
            }
        }
        return room
    }

    /// How far down from `box` a translation may grow over the image's own background, before the next
    /// line below or the first ink, less a third of a line to spare.
    static func blankBelow(
        _ box: CGRect, lineHeight: CGFloat, width: CGFloat, beside others: [CGRect],
        of paper: (Int, Int, Int), in pixels: OverlayPixels
    ) -> CGFloat {
        let span = box.minX..<(box.minX + max(width, box.width))
        let spare = lineHeight / 3
        var limit = min(CGFloat(pixels.height), box.maxY + max(box.height, lineHeight * 2))
        for other in others where other.minY >= box.maxY - 1 && other.maxX > span.lowerBound && other.minX < span.upperBound {
            limit = min(limit, other.minY)
        }
        let left = max(0, Int(span.lowerBound.rounded(.down))), right = min(pixels.width, Int(span.upperBound.rounded(.up)))
        let start = Int(box.maxY.rounded(.up)) + 2, end = Int(limit.rounded(.down))
        guard left < right, start < end else { return 0 }
        var lastBlank = start
        rows: for y in start..<end {
            for x in left..<right where OverlayLineColors.distance(pixels.rgb(x, y), paper) > OverlayLineColors.inkDistance {
                break rows
            }
            lastBlank = y + 1
        }
        return max(0, CGFloat(lastBlank) - box.maxY - spare)
    }

    // MARK: - Layout

    struct Layout {
        var lines: [CTLine]
        /// Each line's baseline origin, in image pixels with a top-left origin.
        var origins: [CGPoint]
    }

    /// The translation set in `box` at `size`: as is if it fits, a little smaller if that is enough.
    /// For a language of words it runs on to the right into `room`, then down into `below`, and only
    /// then shrinks. CJK shrinks in place. After that it is cut short with an ellipsis.
    static func layout(
        _ text: String,
        box: CGRect,
        room: CGFloat,
        members: [OverlaySourceLine],
        size: CGFloat,
        bold: Bool,
        isCJK: Bool,
        color: CGColor,
        minimumScale: CGFloat = InPlaceTranslationRenderer.minimumScale,
        widens: Bool,
        below: CGFloat = 0
    ) -> Layout {
        let rawPitch = members.count > 1
            ? (members[members.count - 1].box.midY - members[0].box.midY) / CGFloat(members.count - 1)
            : box.height
        let fallbackPitch = max(members.map(\.box.height).max() ?? box.height, size, 1)
        let pitch = (rawPitch.isFinite && rawPitch >= fallbackPitch * 0.5) ? rawPitch : fallbackPitch
        let capacity = (CGFloat(members.count) + 0.1) * pitch
        let wide = members.count > 1 && !widens ? box.width : max(room, box.width)
        var steps: [(scale: CGFloat, width: CGFloat, capacity: CGFloat)] = [(1, box.width, capacity), (0.95, box.width, capacity)]
        if widens {
            for factor in [1.15, 1.3, 1.5, 1.75, 2.0, 2.5] where box.width * factor < wide {
                steps.append((1, box.width * factor, capacity))
            }
            if wide > box.width { steps.append((1, wide, capacity)) }
            if below > 0 { steps.append((1, wide, capacity + below)) }
            for scale in stride(from: 0.95, through: minimumScale - 0.001, by: -0.05) {
                steps.append((scale, wide, capacity + below))
            }
        } else {
            steps.append((0.9, box.width, capacity))
            let first: CGFloat = wide > box.width ? 1 : 0.85
            for scale in stride(from: first, through: minimumScale - 0.001, by: -0.05) {
                steps.append((scale, wide, capacity))
            }
        }
        // A label or a heading stands on one line: it shrinks and is cut short rather than wrapping
        // into a two-line paragraph where one short label used to be.
        let singleLine = members.count == 1
        for step in steps where step.scale >= minimumScale - 0.001 {
            let lines = typeset(text, font: font(size: size * step.scale, bold: bold, isCJK: isCJK), width: step.width, color: color)
            if singleLine, lines.count > 1 { continue }
            if CGFloat(lines.count) * pitch * step.scale <= step.capacity {
                let grows = CGFloat(lines.count) * pitch * step.scale > capacity
                return place(lines, in: box, pitch: pitch * step.scale, fromTop: true)
            }
        }
        // Cut short: as many lines as fit, the last ending in an ellipsis.
        // The truncation is measured in the original box's width: a line cut short may run on into the
        // room beside it, but it must not be typeset wide enough to leave the image.
        let small = font(size: size * minimumScale, bold: bold, isCJK: isCJK)
        let linePitch = pitch * minimumScale
        let truncationWidth = singleLine ? box.width : max(box.width, min(wide, box.width * 2.5))
        var lines = typeset(text, font: small, width: truncationWidth, color: color)
        // A label stays on one line even when blank rows below it would allow a second.
        let fitting = singleLine ? 1 : max(1, Int((capacity + (widens ? below : 0)) / linePitch))
        if lines.count > fitting {
            let lastRange = CTLineGetStringRange(lines[fitting - 1])
            let rest = (text as NSString).substring(from: lastRange.location)
            let full = CTLineCreateWithAttributedString(attributedString(rest, font: small, color: color))
            let ellipsis = CTLineCreateWithAttributedString(attributedString("…", font: small, color: color))
            lines = Array(lines.prefix(fitting - 1)) + [CTLineCreateTruncatedLine(full, Double(truncationWidth), .end, ellipsis) ?? full]
        }
        return place(lines, in: box, pitch: linePitch, fromTop: true)
    }

    /// The system font for the target language (Chinese in PingFang, Japanese in Hiragino),
    /// semibold for a heading.
    static func font(size: CGFloat, bold: Bool, isCJK: Bool) -> CTFont {
        let code: CFString? = isCJK ? ("zh-Hans" as CFString) : nil
        return CTFontCreateUIFontForLanguage(bold ? .emphasizedSystem : .system, size, code)
            ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
    }

    private static func typeset(_ text: String, font: CTFont, width: CGFloat, color: CGColor) -> [CTLine] {
        let framesetter = CTFramesetterCreateWithAttributedString(attributedString(text, font: font, color: color))
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: max(width, CTFontGetSize(font)), height: 100_000), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        return (CTFrameGetLines(frame) as? [CTLine]) ?? []
    }

    private static func attributedString(_ text: String, font: CTFont, color: CGColor) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ])
    }

    /// Lines stacked at `pitch` from the box's left edge, the block centered in the box's height,
    /// or, grown into the room below, from the box's top.
    private static func place(_ lines: [CTLine], in box: CGRect, pitch: CGFloat, fromTop: Bool) -> Layout {
        let height = CGFloat(lines.count) * pitch
        let top = fromTop ? box.minY : box.midY - height / 2
        let origins = lines.indices.map { index -> CGPoint in
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            CTLineGetTypographicBounds(lines[index], &ascent, &descent, &leading)
            let slotMiddle = top + pitch * (CGFloat(index) + 0.5)
            return CGPoint(x: box.minX, y: slotMiddle + (ascent - descent) / 2)
        }
        return Layout(lines: lines, origins: origins)
    }
}

// MARK: - Pixels

/// The pixels of an RGBA bitmap, read in place (top-left origin).
struct OverlayPixels {
    let base: UnsafeMutablePointer<UInt8>
    let width: Int
    let height: Int
    let bytesPerRow: Int

    func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
        let offset = y * bytesPerRow + x * 4
        return (Int(base[offset]), Int(base[offset + 1]), Int(base[offset + 2]))
    }
}

/// A line's measured background and ink.
struct OverlayLineColors {
    let background: CGColor
    let ink: CGColor
    let paper: (Int, Int, Int)
    /// The rows the text's ink covers, top to bottom, in image pixels; nil when none stood out.
    let inkRows: ClosedRange<CGFloat>?

    /// How far from the background a pixel must be to count as ink.
    static let inkDistance = 120

    static func distance(_ pixel: (Int, Int, Int), _ other: (Int, Int, Int)) -> Int {
        abs(pixel.0 - other.0) + abs(pixel.1 - other.1) + abs(pixel.2 - other.2)
    }

    init(pixels: OverlayPixels, box: CGRect) {
        let outer = box.insetBy(dx: -2, dy: -2).integral
            .intersection(CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))
        guard !outer.isNull, outer.width >= 3, outer.height >= 3 else {
            background = CGColor(gray: 1, alpha: 1)
            ink = CGColor(gray: 0, alpha: 1)
            paper = (255, 255, 255)
            inkRows = nil
            return
        }
        let left = Int(outer.minX), right = Int(outer.maxX) - 1, top = Int(outer.minY), bottom = Int(outer.maxY) - 1
        var border: [(Int, Int, Int)] = []
        for x in left...right { border.append(pixels.rgb(x, top)); border.append(pixels.rgb(x, bottom)) }
        for y in top...bottom { border.append(pixels.rgb(left, y)); border.append(pixels.rgb(right, y)) }
        let paper = Self.medianRGB(border)
        self.paper = paper
        var inked: [(pixel: (Int, Int, Int), distance: Int)] = []
        var firstRow: Int?
        var lastRow: Int?
        for y in (top + 1)..<bottom {
            for x in (left + 1)..<right {
                let pixel = pixels.rgb(x, y)
                let away = Self.distance(pixel, paper)
                if away > Self.inkDistance {
                    inked.append((pixel, away))
                    if firstRow == nil { firstRow = y }
                    lastRow = y
                }
            }
        }
        inkRows = firstRow.flatMap { first in lastRow.map { CGFloat(first)...CGFloat($0 + 1) } }
        background = Self.color(paper)
        if inked.isEmpty {
            let light = paper.0 + paper.1 + paper.2 > 3 * 128
            ink = CGColor(gray: light ? 0 : 1, alpha: 1)
        } else {
            let inkiest = inked.sorted { $0.distance > $1.distance }.prefix(max(1, inked.count / 2)).map(\.pixel)
            ink = Self.color(Self.medianRGB(Array(inkiest)))
        }
    }

    static func medianRGB(_ values: [(Int, Int, Int)]) -> (Int, Int, Int) {
        guard !values.isEmpty else { return (255, 255, 255) }
        func channel(_ pick: ((Int, Int, Int)) -> Int) -> Int {
            let sorted = values.map(pick).sorted()
            return sorted[sorted.count / 2]
        }
        return (channel { $0.0 }, channel { $0.1 }, channel { $0.2 })
    }

    static func color(_ rgb: (Int, Int, Int)) -> CGColor {
        CGColor(srgbRed: CGFloat(rgb.0) / 255, green: CGFloat(rgb.1) / 255, blue: CGFloat(rgb.2) / 255, alpha: 1)
    }
}

/// Minimal union-find for grouping lines into blocks, columns and size runs.
private struct LineClusters {
    private var parent: [Int]

    init(count: Int) {
        parent = Array(0..<count)
    }

    private mutating func find(_ value: Int) -> Int {
        var value = value
        while parent[value] != value {
            parent[value] = parent[parent[value]]
            value = parent[value]
        }
        return value
    }

    mutating func join(_ a: Int, _ b: Int) {
        let rootA = find(a), rootB = find(b)
        if rootA != rootB { parent[rootB] = rootA }
    }

    var groups: [[Int]] {
        var buckets: [Int: [Int]] = [:]
        for index in parent.indices {
            buckets[Self.root(of: parent, index), default: []].append(index)
        }
        return Array(buckets.values)
    }

    /// The group's root without compressing the path: `groups` may be read more than once.
    static func root(of parent: [Int], _ value: Int) -> Int {
        var value = value
        while parent[value] != value { value = parent[value] }
        return value
    }
}
