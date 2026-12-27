import AppKit

/// The annotation tools offered by the editor.
enum AnnotationTool: String, CaseIterable, Identifiable {
    case rectangle
    case arrow
    case freehand
    case text
    case mosaic

    var id: String { rawValue }

    /// SF Symbol shown on the toolbar button.
    var symbolName: String {
        switch self {
        case .rectangle: "rectangle"
        case .arrow: "arrow.up.right"
        case .freehand: "scribble"
        case .text: "textformat"
        case .mosaic: "squareshape.split.3x3"
        }
    }

    var title: String {
        switch self {
        case .rectangle: String(localized: "Rectangle")
        case .arrow: String(localized: "Arrow")
        case .freehand: String(localized: "Freehand")
        case .text: String(localized: "Text")
        case .mosaic: String(localized: "Mosaic")
        }
    }
}

/// One drawn shape. Points are in image pixels with a top-left origin, so a shape means the same
/// thing on screen and in the exported bitmap.
struct Annotation: Identifiable {
    let id = UUID()
    var tool: AnnotationTool
    var points: [CGPoint]
    var color: NSColor
    var lineWidth: CGFloat
    var text: String = ""
    /// Text keeps its own size so it can be resized after it is placed.
    var fontSize: CGFloat?

    /// The shape's bounding box, normalized so any drag direction works.
    var bounds: CGRect {
        guard let first = points.first else { return .zero }
        return points.dropFirst().reduce(CGRect(origin: first, size: .zero)) { rect, point in
            rect.union(CGRect(origin: point, size: .zero))
        }
    }
}

/// Draws annotations in image-pixel space, shared by the on-screen canvas and the export.
///
/// Points are stored with a top-left origin (matching OCR and the canvas), while the drawing context
/// counts from the bottom-left, so every coordinate is flipped on the way in.
enum AnnotationRenderer {
    static func draw(_ annotation: Annotation, in context: CGContext, image: CGImage?, imageHeight: CGFloat) {
        func flip(_ point: CGPoint) -> CGPoint {
            CGPoint(x: point.x, y: imageHeight - point.y)
        }
        func flipRect(_ points: [CGPoint]) -> CGRect? {
            guard let rect = normalizedRect(points) else { return nil }
            return CGRect(
                x: rect.minX,
                y: imageHeight - rect.maxY,
                width: rect.width,
                height: rect.height
            )
        }

        switch annotation.tool {
        case .rectangle:
            guard let rect = flipRect(annotation.points) else { return }
            context.setStrokeColor(annotation.color.cgColor)
            context.setLineWidth(annotation.lineWidth)
            context.stroke(rect)
        case .arrow:
            guard let start = annotation.points.first, let end = annotation.points.last else { return }
            drawArrow(from: flip(start), to: flip(end), color: annotation.color, width: annotation.lineWidth, in: context)
        case .freehand:
            drawStroke(annotation.points.map(flip), color: annotation.color, width: annotation.lineWidth, in: context)
        case .text:
            guard let point = annotation.points.first else { return }
            drawText(
                annotation.text,
                at: flip(point),
                color: annotation.color,
                size: annotation.fontSize ?? maxTextSize(for: annotation.lineWidth),
                in: context
            )
        case .mosaic:
            guard let rect = flipRect(annotation.points) else { return }
            drawMosaic(rect, image: image, in: context)
        }
    }

    private static func normalizedRect(_ points: [CGPoint]) -> CGRect? {
        guard let first = points.first, let last = points.last else { return nil }
        let rect = CGRect(
            x: min(first.x, last.x),
            y: min(first.y, last.y),
            width: abs(first.x - last.x),
            height: abs(first.y - last.y)
        )
        return rect.width > 1 && rect.height > 1 ? rect : nil
    }

    private static func drawStroke(_ points: [CGPoint], color: NSColor, width: CGFloat, in context: CGContext) {
        guard points.count > 1 else { return }
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(width)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.beginPath()
        context.move(to: points[0])
        for point in points.dropFirst() {
            context.addLine(to: point)
        }
        context.strokePath()
    }

    private static func drawArrow(from start: CGPoint, to end: CGPoint, color: NSColor, width: CGFloat, in context: CGContext) {
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(width)
        context.setLineCap(.round)

        // Shorten the shaft so the head is not buried in it.
        let angle = atan2(end.y - start.y, end.x - start.x)
        // An arrow has to read at a glance on a Retina shot; the stroke alone is too thin.
        let head: CGFloat = max(18, width * 6)
        let shaftEnd = CGPoint(
            x: end.x - cos(angle) * head * 0.6,
            y: end.y - sin(angle) * head * 0.6
        )
        context.move(to: start)
        context.addLine(to: shaftEnd)
        context.strokePath()

        let left = CGPoint(
            x: end.x - cos(angle - .pi / 7) * head,
            y: end.y - sin(angle - .pi / 7) * head
        )
        let right = CGPoint(
            x: end.x - cos(angle + .pi / 7) * head,
            y: end.y - sin(angle + .pi / 7) * head
        )
        context.beginPath()
        context.move(to: end)
        context.addLine(to: left)
        context.addLine(to: right)
        context.closePath()
        context.setFillColor(color.cgColor)
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(max(1, width * 0.6))
        context.drawPath(using: .fillStroke)
    }

    /// Default type size for a text annotation, from the stroke width the toolbar exposes.
    static func maxTextSize(for lineWidth: CGFloat) -> CGFloat {
        max(12, lineWidth * 6)
    }

    private static func drawText(_ text: String, at point: CGPoint, color: NSColor, size: CGFloat, in context: CGContext) {
        guard !text.isEmpty else { return }
        let font = NSFont.systemFont(ofSize: size, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
        ]
        let string = NSAttributedString(string: text, attributes: attributes)
        let textSize = string.size()
        // NSAttributedString.draw uses NSGraphicsContext.current, not the CGContext argument.
        // Bind the target context for both on-screen drawing and bitmap export.
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        // A text baseline sits at its bottom; the point is the top-left of the text block.
        string.draw(at: CGPoint(x: point.x, y: point.y - textSize.height))
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func drawMosaic(_ rect: CGRect, image: CGImage?, in context: CGContext) {
        guard let image else { return }
        let pixelRect = rect.integral.intersection(
            CGRect(x: 0, y: 0, width: image.width, height: image.height)
        )
        guard !pixelRect.isNull, pixelRect.width >= 2, pixelRect.height >= 2,
              let cropped = image.cropping(to: CGRect(
                x: pixelRect.minX,
                y: CGFloat(image.height) - pixelRect.maxY,
                width: pixelRect.width,
                height: pixelRect.height
              )) else { return }

        let block: CGFloat = 10
        let smallWidth = max(1, Int(pixelRect.width / block))
        let smallHeight = max(1, Int(pixelRect.height / block))
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let small = CGContext(
            data: nil, width: smallWidth, height: smallHeight, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        small.interpolationQuality = .high
        small.draw(cropped, in: CGRect(x: 0, y: 0, width: smallWidth, height: smallHeight))
        guard let blockImage = small.makeImage() else { return }

        context.saveGState()
        context.interpolationQuality = .none
        context.draw(blockImage, in: pixelRect)
        context.restoreGState()
    }
}
