import AppKit
import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import MoePeek

@Suite
struct OCRGeometryTests {
    @Test func convertsNormalizedVisionBoxToPixelRect() {
        // Vision: origin bottom-left, normalized 0...1
        let box = CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.25)
        let rect = OCRGeometry.pixelRect(normalizedBox: box, imageWidth: 200, imageHeight: 100)
        #expect(rect == CGRect(x: 50, y: 50, width: 100, height: 25))
    }

    @Test func expandsAndClampsToImageBounds() {
        let bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
        let rect = CGRect(x: 10, y: 10, width: 20, height: 20)
        let expanded = OCRGeometry.expanded(rect, inset: 5, bounds: bounds)
        #expect(expanded == CGRect(x: 5, y: 5, width: 30, height: 30))

        let nearEdge = CGRect(x: 0, y: 0, width: 10, height: 10)
        let clamped = OCRGeometry.expanded(nearEdge, inset: 8, bounds: bounds)
        #expect(clamped.minX == 0)
        #expect(clamped.minY == 0)
    }
}

@Suite
struct OCRReadingOrderTests {
    @Test func sortsTopToBottomThenLeftToRight() {
        let topRight = OCRTextRegion(text: "b", boundingBox: CGRect(x: 0.6, y: 0.8, width: 0.2, height: 0.1), confidence: 1)
        let topLeft = OCRTextRegion(text: "a", boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.2, height: 0.1), confidence: 1)
        let bottom = OCRTextRegion(text: "c", boundingBox: CGRect(x: 0.1, y: 0.2, width: 0.2, height: 0.1), confidence: 1)

        let sorted = ScreenCaptureOCR.sortedInReadingOrder([bottom, topRight, topLeft])
        #expect(sorted.map(\.text) == ["a", "b", "c"])
    }

    @Test func keepsNearEqualRowsInLeftToRightOrder() {
        let left = OCRTextRegion(text: "left", boundingBox: CGRect(x: 0.05, y: 0.50, width: 0.2, height: 0.1), confidence: 1)
        let right = OCRTextRegion(text: "right", boundingBox: CGRect(x: 0.55, y: 0.505, width: 0.2, height: 0.1), confidence: 1)

        let sorted = ScreenCaptureOCR.sortedInReadingOrder([right, left])
        #expect(sorted.map(\.text) == ["left", "right"])
    }
}

// MARK: - Grouping

@Suite
struct OverlayLineGrouperTests {
    /// Five body lines of one paragraph: full measure, nearly touching rows, no sentence ends.
    private func paragraph(x: CGFloat = 100, top: CGFloat = 100, lineHeight: CGFloat = 30, count: Int) -> [OverlayTextLine] {
        (0..<count).map { index in
            OverlayTextLine(
                text: "a line of body text that fills the column",
                box: CGRect(x: x, y: top + CGFloat(index) * lineHeight, width: 700, height: 24)
            )
        }
    }

    @Test func wrapsFullLinesIntoOneParagraph() {
        let grouped = OverlayLineGrouper.organize(paragraph(count: 5))
        #expect(grouped.groups.count == 1)
        #expect(grouped.groups.first?.count == 5)
    }

    @Test func keepsWidelySeparatedListItemsApart() {
        // Sidebar items: short labels, a gap of about one line between them.
        let items = (0..<5).map { index in
            OverlayTextLine(
                text: "Item \(index)",
                box: CGRect(x: 40, y: 100 + CGFloat(index) * 62, width: 110, height: 26)
            )
        }
        let grouped = OverlayLineGrouper.organize(items)
        #expect(grouped.groups.count == 5)
        #expect(grouped.groups.allSatisfy { $0.count == 1 })
    }

    @Test func closesTheParagraphAfterALineEndingOnAPeriod() {
        var lines = paragraph(count: 3)
        // The middle line ends a sentence, so the third line starts a new unit.
        lines[1].text = "a paragraph ends here."
        let grouped = OverlayLineGrouper.organize(lines)
        #expect(grouped.groups.first?.count == 2)
        #expect(grouped.groups.last?.count == 1)
    }

    @Test func keepsSidebarAndBodyInSeparateColumns() {
        var lines: [OverlayTextLine] = []
        for index in 0..<3 {
            lines.append(OverlayTextLine(
                text: "Label \(index)",
                box: CGRect(x: 40, y: 100 + CGFloat(index) * 30, width: 100, height: 26)
            ))
            lines.append(OverlayTextLine(
                text: "Body line that fills the main column",
                box: CGRect(x: 400, y: 100 + CGFloat(index) * 30, width: 700, height: 26)
            ))
        }
        let grouped = OverlayLineGrouper.organize(lines)
        // No unit may mix a sidebar label with a body line.
        for group in grouped.groups {
            let boxes = group.map { grouped.lines[$0].box.minX }
            #expect(boxes.allSatisfy { $0 < 200 } || boxes.allSatisfy { $0 >= 400 })
        }
    }

    @Test func mergesPiecesOfOneRowAndJoinsCJKWithoutSpaces() {
        let left = OverlayTextLine(text: "这是一段", box: CGRect(x: 100, y: 100, width: 120, height: 26))
        let right = OverlayTextLine(text: "连续的文字", box: CGRect(x: 222, y: 100, width: 130, height: 26))
        let grouped = OverlayLineGrouper.organize([left, right])
        #expect(grouped.lines.count == 1)
        #expect(grouped.lines.first?.text == "这是一段连续的文字")
    }
}

// MARK: - Rendering

@Suite
struct InPlaceTranslationRendererTests {
    /// A dark plate with a light line of text in the middle.
    private func darkPlate(width: Int = 400, height: Int = 80) throws -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(srgbRed: 0.13, green: 0.14, blue: 0.16, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateUIFontForLanguage(.system, 20, nil)!
        let attributed = NSAttributedString(string: "Original English words", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        ])
        context.textPosition = CGPoint(x: 20, y: CGFloat(height) - 30)
        CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
        return try #require(context.makeImage())
    }

    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> (Int, Int, Int) {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = try #require(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        // Bitmap rows start at the image's top.
        let offset = y * context.bytesPerRow + x * 4
        return (Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2]))
    }

    @Test func returnsOriginalWhenThereIsNothingToPaint() throws {
        let image = try darkPlate()
        #expect(InPlaceTranslationRenderer.render(image: image, units: [], isCJKTarget: true, scale: 2) == nil)
    }

    /// The whole point of the new renderer: the plate under a line is the line's own measured
    /// background, not a light note pasted over a dark surface.
    @Test func coversLineWithItsOwnBackgroundNotAWhitePlate() throws {
        let image = try darkPlate()
        let unit = OverlayRenderUnit(
            lines: [OverlaySourceLine(text: "Original English words", box: CGRect(x: 18, y: 40, width: 250, height: 28))],
            translations: ["翻译后的文字"]
        )
        let rendering = try #require(InPlaceTranslationRenderer.render(image: image, units: [unit], isCJKTarget: true, scale: 2))
        let rendered = rendering.image

        // A point inside the covered band past the new glyphs keeps the dark background.
        let corner = try pixel(rendered, 235, 50)
        #expect(corner.0 < 80 && corner.1 < 80 && corner.2 < 80, "background should stay dark, got \(corner)")
    }

    @Test func translationIsDrawnWhereTheOriginalWas() throws {
        let image = try darkPlate()
        let unit = OverlayRenderUnit(
            lines: [OverlaySourceLine(text: "Original English words", box: CGRect(x: 18, y: 40, width: 250, height: 28))],
            translations: ["翻译后的文字"]
        )
        let rendering = try #require(InPlaceTranslationRenderer.render(image: image, units: [unit], isCJKTarget: true, scale: 2))
        let rendered = rendering.image

        // Some pixel in the band must be light now: that is the new text's ink.
        var foundLight = false
        for x in stride(from: 20, to: 260, by: 3) {
            for y in 44..<66 {
                let rgb = try pixel(rendered, x, y)
                if rgb.0 > 180, rgb.1 > 180, rgb.2 > 180 { foundLight = true }
            }
        }
        #expect(foundLight, "translation ink should be visible inside the original line's box")
    }

    @Test func characterBoxesKeepGraphemeClustersWhole() throws {
        let text = "A👩‍💻𠮷"
        let image = try darkPlate()
        let unit = OverlayRenderUnit(
            lines: [OverlaySourceLine(text: "Original English words", box: CGRect(x: 18, y: 40, width: 250, height: 28))],
            translations: [text]
        )
        let rendering = try #require(InPlaceTranslationRenderer.render(image: image, units: [unit], isCJKTarget: true, scale: 2))
        let span = try #require(rendering.spans.first)
        #expect(span.characters.map(\.text).joined() == text)
        #expect(span.characters.count == 3)

        let fallback = InPlaceTranslationRenderer.characterBoxes(
            text: text,
            box: CGRect(x: 0, y: 0, width: 300, height: 30),
            isCJK: true,
            startingOrder: 7
        )
        #expect(fallback.map(\.text).joined() == text)
        #expect(fallback.count == 3)
        #expect(fallback.map(\.order) == [7, 8, 9])
    }

    @Test func typeSizeFollowsTheLineWidth() {
        // A wide line reads as a larger size than a narrow one of the same font.
        let wide = OverlaySourceLine(text: "Hello world", box: CGRect(x: 0, y: 0, width: 200, height: 30))
        let narrow = OverlaySourceLine(text: "Hello world", box: CGRect(x: 0, y: 0, width: 100, height: 30))
        let wideSize = InPlaceTranslationRenderer.typeSize(of: wide)
        let narrowSize = InPlaceTranslationRenderer.typeSize(of: narrow)
        #expect(wideSize > narrowSize * 1.5)
        // The height bounds the estimate.
        #expect(wideSize <= wide.box.height * 1.25)
    }

    @Test func readableFloorIsNilForAPageOfSmallPrint() {
        let small = Array(repeating: CGFloat(18), count: 10)   // 9 pt on a 2× capture
        #expect(InPlaceTranslationRenderer.readableFloor(isCJK: false, scale: 2, sizes: small) == nil)
        let normal = Array(repeating: CGFloat(30), count: 10)  // 15 pt
        #expect(InPlaceTranslationRenderer.readableFloor(isCJK: true, scale: 2, sizes: normal) == 26)
    }

    @Test func erasureGrowsForDescendersButStopsAtKeptLines() {
        let box = CGRect(x: 100, y: 100, width: 200, height: 20)
        let above = CGRect(x: 100, y: 70, width: 200, height: 20)
        let below = CGRect(x: 100, y: 130, width: 200, height: 20)
        let covered = InPlaceTranslationRenderer.erasure(of: box, keeping: [above, below])
        #expect(covered.minY >= above.maxY)
        #expect(covered.maxY <= below.minY)
        #expect(covered.width > box.width)
    }
}

@Suite
struct OCRTextRegionTests {
    @Test func usabilityIgnoresBlankAndDegenerateRegions() {
        let blank = OCRTextRegion(text: "   \n", boundingBox: CGRect(x: 0, y: 0, width: 1, height: 1), confidence: 1)
        let zeroWidth = OCRTextRegion(text: "a", boundingBox: CGRect(x: 0, y: 0, width: 0, height: 1), confidence: 1)
        let good = OCRTextRegion(text: "a", boundingBox: CGRect(x: 0, y: 0, width: 0.1, height: 0.1), confidence: 0.2)
        #expect(!blank.isUsable)
        #expect(!zeroWidth.isUsable)
        #expect(good.isUsable)
    }
}

@Suite
struct ScreenshotOverlayPlanningTests {
    @Test func detectsCJKCodes() {
        #expect(ScreenshotTranslationOverlayCoordinator.isCJK("zh-Hans"))
        #expect(ScreenshotTranslationOverlayCoordinator.isCJK("zh-Hant"))
        #expect(ScreenshotTranslationOverlayCoordinator.isCJK("ja"))
        #expect(ScreenshotTranslationOverlayCoordinator.isCJK("ko"))
        #expect(!ScreenshotTranslationOverlayCoordinator.isCJK("en"))
        #expect(!ScreenshotTranslationOverlayCoordinator.isCJK("de"))
    }

    @Test func planUsesTopLeftPixelBoxes() throws {
        // A 200×100 image; Vision box at the bottom half maps to a top-half pixel box.
        let image = try #require(makeSolidImage(width: 200, height: 100))
        let region = OCRTextRegion(
            text: "Hello",
            boundingBox: CGRect(x: 0.1, y: 0.0, width: 0.5, height: 0.5),
            confidence: 1
        )
        let plan = ScreenshotTranslationOverlayCoordinator.plan(for: [region], in: image)
        let box = try #require(plan.first?.lines.first?.box)
        #expect(box.minX == 20)
        #expect(box.minY == 50)
        #expect(box.width == 100)
        #expect(box.height == 50)
    }
}

// MARK: - Helpers

private func makeSolidImage(width: Int, height: Int) -> CGImage? {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()
}
