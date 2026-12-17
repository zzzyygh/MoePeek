import CoreGraphics
import Foundation

/// One visual line of recognized text, in image pixels with a top-left origin.
struct OverlayTextLine: Sendable, Equatable {
    var text: String
    var box: CGRect
}

/// Lines ready to translate: merged, in reading order, and grouped into units.
struct OverlayGroupedText: Sendable, Equatable {
    var lines: [OverlayTextLine]
    /// Indices into `lines`, grouped into translation units.
    var groups: [[Int]]
}

/// Turns OCR observations into translation units.
///
/// Translating a paragraph whole reads far better than line by line, while the painting still needs
/// the geometry of every line. Three steps, all inside one column:
/// 1. Observations that sit on one visual row are merged (Vision returns a row field by field).
/// 2. A line that wraps into the next joins it; every other line stands alone.
/// 3. Columns are read apart, so a sidebar next to body text never merges into it.
enum OverlayLineGrouper {

    /// Merges, orders and groups `lines`. Input must be in reading order (top → bottom, then left → right).
    static func organize(_ lines: [OverlayTextLine]) -> OverlayGroupedText {
        let usable = lines.filter { $0.box.width > 0.5 && $0.box.height > 0.5 && !$0.text.isEmpty }
        guard !usable.isEmpty else { return OverlayGroupedText(lines: [], groups: []) }

        // Join the pieces of one visual row first: Vision returns a row field by field, and two
        // pieces of the same row sit at different left edges, so they would otherwise be read as
        // two separate columns and never meet.
        let merged = mergeRows(usable)

        let heights = merged.map(\.box.height).sorted()
        let lineHeight = max(heights[heights.count / 2], 1)

        // Columns: lines whose left edges agree within part of a line.
        var columns = LineClusters(count: merged.count)
        for a in merged.indices {
            for b in merged.indices where b > a {
                if abs(merged[a].box.minX - merged[b].box.minX) <= lineHeight * 1.2 {
                    columns.join(a, b)
                }
            }
        }

        var ordered: [OverlayTextLine] = []
        var groups: [[Int]] = []
        let columnGroups = columns.groups.sorted { lhs, rhs in
            let leftA = lhs.map { merged[$0].box.minX }.min() ?? 0
            let leftB = rhs.map { merged[$0].box.minX }.min() ?? 0
            return leftA < leftB
        }
        for members in columnGroups {
            let columnLines = members.map { merged[$0] }.sorted { lhs, rhs in
                if abs(lhs.box.minY - rhs.box.minY) > lineHeight * 0.4 { return lhs.box.minY < rhs.box.minY }
                return lhs.box.minX < rhs.box.minX
            }
            guard !columnLines.isEmpty else { continue }
            let base = ordered.count
            ordered.append(contentsOf: columnLines)
            for group in paragraphGroups(columnLines) {
                groups.append(group.map { $0 + base })
            }
        }
        return OverlayGroupedText(lines: ordered, groups: groups)
    }

    // MARK: - Rows

    /// Merges observations that share a visual row and sit close together (a row Vision returned in
    /// pieces). Pieces of one row are nearer than a line is tall; a neighbouring column is further.
    static func mergeRows(_ lines: [OverlayTextLine]) -> [OverlayTextLine] {
        var merged: [OverlayTextLine] = []
        for line in lines {
            guard var previous = merged.last else {
                merged.append(line)
                continue
            }
            let rowHeight = max(line.box.height, previous.box.height)
            let sameRow = abs(line.box.midY - previous.box.midY) < min(line.box.height, previous.box.height) * 0.5
            let characterWidth = max(1, min(line.box.height, previous.box.height) * 0.5)
            let gap = line.box.minX - previous.box.maxX
            let closeBy = gap >= -characterWidth * 2 && gap < rowHeight * 1.2
            guard sameRow, closeBy else {
                merged.append(line)
                continue
            }
            previous.text = joinOnRow(previous.text, line.text)
            previous.box = previous.box.union(line.box)
            merged[merged.count - 1] = previous
        }
        return merged
    }

    /// The source text of a unit: its lines joined, without spaces between two runs of CJK.
    static func joinedText(_ lines: [OverlayTextLine]) -> String {
        lines.reduce(into: "") { text, line in
            guard !text.isEmpty else { text = line.text; return }
            text = joinOnRow(text, line.text)
        }
    }

    /// A single space between fields; none between two runs of CJK, which are written without spaces.
    private static func joinOnRow(_ left: String, _ right: String) -> String {
        let leftEndsCJK = left.last.map { $0.isCJKCharacter } ?? false
        let rightStartsCJK = right.first.map { $0.isCJKCharacter } ?? false
        return left + ((leftEndsCJK && rightStartsCJK) ? "" : " ") + right
    }

    // MARK: - Paragraphs

    /// Indices grouped into units, in reading order.
    static func paragraphGroups(_ lines: [OverlayTextLine]) -> [[Int]] {
        guard lines.count > 1 else { return lines.isEmpty ? [] : [[0]] }
        let heights = lines.map(\.box.height).sorted()
        let lineHeight = max(heights[heights.count / 2], 1)

        // The typical width of each line's own column stands in for that column's measure.
        // A maximum would be taken from a heading that shares the column's left edge, and no body
        // line would then look full.
        var widths = lines.map(\.box.width).sorted()
        let keep = max(1, Int((Double(widths.count) * 0.9).rounded(.up)))
        widths = Array(widths.suffix(keep))
        let measure = widths[widths.count / 2]

        var units: [[Int]] = []
        var current: [Int] = []
        for index in lines.indices {
            current.append(index)
            let last = index == lines.count - 1
            if !last, wraps(index, lines: lines, measure: measure, lineHeight: lineHeight) {
                continue
            }
            units.append(current)
            current = []
        }
        return units
    }

    private static func wraps(_ index: Int, lines: [OverlayTextLine], measure: CGFloat, lineHeight: CGFloat) -> Bool {
        let next = index + 1
        guard next < lines.count else { return false }
        let line = lines[index], following = lines[next]

        // A list item starts a unit of its own.
        guard !startsListItem(following.text) else { return false }
        // Vertical text cannot wrap into horizontal lines.
        guard line.box.height <= line.box.width * 1.5, following.box.height <= following.box.width * 1.5 else { return false }
        // Same column. A list item's wrapped rows sit a hanging indent to the right of its bullet,
        // so the tolerance covers a couple of characters.
        guard abs(line.box.minX - following.box.minX) <= lineHeight * 1.2 else { return false }
        // One line under the next. Vision's box is taller than its type, so the rows of a paragraph
        // sit close together relative to a line's height, while separated list items leave a wider band.
        let gap = following.box.minY - line.box.maxY
        guard gap > -lineHeight * 0.35, gap < lineHeight * 0.55 else { return false }
        // The line above must be filled to the column's measure; a short line ends a paragraph.
        guard measure > 0, line.box.width >= measure * 0.85 else { return false }
        // A line ending a sentence does not carry on.
        guard !endsSentence(line.text) else { return false }
        return true
    }

    private static func startsListItem(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first else { return false }
        if "•·◦▪▫‣⁃-–—*+".contains(first) { return true }
        let scalars = Array(trimmed.unicodeScalars.prefix(4))
        if let firstScalar = scalars.first, CharacterSet.decimalDigits.contains(firstScalar) {
            if let marker = scalars.firstIndex(where: { ".)、".contains(Character($0)) }), marker <= 3 { return true }
        }
        if scalars.count >= 2, "（(".contains(Character(scalars[0])), CharacterSet.decimalDigits.contains(scalars[1]) { return true }
        return false
    }

    private static func endsSentence(_ text: String) -> Bool {
        let enders: Set<Character> = ["。", "！", "？", ".", "!", "?", "：", ":", "；", ";", "…"]
        let closers: Set<Character> = ["”", "」", "』", "\"", "'", ")", "）", "】", "》"]
        var characters = Array(text.trimmingCharacters(in: .whitespacesAndNewlines).reversed())
        while let last = characters.first, closers.contains(last) {
            characters.removeFirst()
        }
        guard let last = characters.first else { return false }
        return enders.contains(last)
    }
}

extension Character {
    /// Characters written in Chinese, Japanese or Korean, which are set without spaces.
    var isCJKCharacter: Bool {
        guard let scalar = unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3040...0x30FF,   // Hiragana, Katakana
             0x3400...0x4DBF,   // CJK Extension A
             0x4E00...0x9FFF,   // CJK Unified
             0xF900...0xFAFF,   // CJK Compatibility
             0xFF00...0xFFEF,   // Full-width forms
             0xAC00...0xD7AF:   // Hangul
            return true
        default:
            return false
        }
    }
}

/// Minimal union-find for grouping lines into columns.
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

    private static func root(of parent: [Int], _ value: Int) -> Int {
        var value = value
        while parent[value] != value { value = parent[value] }
        return value
    }
}
