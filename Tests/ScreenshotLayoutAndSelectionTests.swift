import CoreGraphics
import Foundation
import Testing
@testable import MoePeek

@MainActor
@Suite struct CapturePanelLayoutTests {
    @Test func imageStaysOnSelectedRectWhenToolbarWidensWindow() {
        let rect = CGRect(x: 300, y: 200, width: 240, height: 180)
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let layout = CapturePanelController.layout(for: rect, visibleFrame: visible)

        #expect(layout.imageGlobalOrigin == rect.origin)
        #expect(layout.size.height == rect.height + 78)
        #expect(!layout.toolbarFrame.intersects(layout.imageFrame))
    }

    @Test func toolbarMovesBelowWithoutMovingImageAtTopEdge() {
        let rect = CGRect(x: 100, y: 800, width: 300, height: 90)
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let layout = CapturePanelController.layout(for: rect, visibleFrame: visible)

        #expect(layout.imageGlobalOrigin == rect.origin)
        #expect(layout.toolbarFrame.minY == 0)
        #expect(layout.imageFrame.minY == 78)
        #expect(!layout.toolbarFrame.intersects(layout.imageFrame))
    }
}

@Suite struct FrozenScreenPairingTests {
    @Test func sameWidthDisplaysKeepTheirOwnImages() throws {
        let red = try makeImage(width: 20, height: 20, red: 1, green: 0, blue: 0)
        let blue = try makeImage(width: 20, height: 20, red: 0, green: 0, blue: 1)
        let screens = [CGRect(x: 0, y: 0, width: 20, height: 20), CGRect(x: 20, y: 0, width: 20, height: 20)]
        let paired = ScreenCaptureOCR.pairFrozenScreens(
            captured: [1: red, 2: blue],
            screens: screens,
            scales: [1, 1]
        )
        #expect(paired.count == 2)
        #expect(paired.map(\.displayIndex) == [1, 2])
        #expect(try pixel(paired[0].image) == [255, 0, 0])
        #expect(try pixel(paired[1].image) == [0, 0, 255])
    }

    @Test func failedDisplayNeverBorrowsAnotherDisplaysImage() throws {
        let blue = try makeImage(width: 20, height: 20, red: 0, green: 0, blue: 1)
        let screens = [CGRect(x: 0, y: 0, width: 20, height: 20), CGRect(x: 20, y: 0, width: 20, height: 20)]
        let paired = ScreenCaptureOCR.pairFrozenScreens(
            captured: [2: blue],
            screens: screens,
            scales: [1, 1]
        )
        #expect(paired.count == 1)
        #expect(paired.first?.displayIndex == 2)
        #expect(paired.first?.frame == screens[1])
    }

    @Test func sizePairingHandlesSwappedCaptureOrderOnlyWhenAllSucceeded() throws {
        let red = try makeImage(width: 20, height: 20, red: 1, green: 0, blue: 0)
        let blue = try makeImage(width: 30, height: 20, red: 0, green: 0, blue: 1)
        let small = CGRect(x: 0, y: 0, width: 20, height: 20)
        let wide = CGRect(x: 20, y: 0, width: 30, height: 20)
        let paired = ScreenCaptureOCR.pairFrozenScreens(
            captured: [1: blue, 2: red],
            screens: [small, wide],
            scales: [1, 1]
        )
        #expect(paired.count == 2)
        #expect(try pixel(paired[0].image) == [255, 0, 0])
        #expect(try pixel(paired[1].image) == [0, 0, 255])
    }

    private func makeImage(width: Int, height: Int, red: CGFloat, green: CGFloat, blue: CGFloat) throws -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    private func pixel(_ image: CGImage) throws -> [Int] {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = try #require(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let data = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        return [Int(data[0]), Int(data[1]), Int(data[2])]
    }
}

@Suite struct ParallelModelSelectionTests {
    @Test func defaultModelCountsTowardCapAndIsNeverDropped() {
        let extras = Set((1...20).map { String(format: "m%02d", $0) })
        let active = ParallelModelSelection.activeModels(defaultModel: "z-default", enabled: extras)
        #expect(active.count == 20)
        #expect(active.first == "z-default")
        #expect(Set(active).isSuperset(of: Set(["m01", "m19"])))
        #expect(!active.contains("m20"))
    }

    @Test func emptyDefaultNeverCreatesAnEmptyModelSlot() {
        let active = ParallelModelSelection.activeModels(defaultModel: " ", enabled: ["", "m02", "m01"])
        #expect(active == ["m01", "m02"])
        let onlyEmptyDefault = ParallelModelSelection.activeModels(defaultModel: "", enabled: ["", "  "])
        #expect(onlyEmptyDefault.isEmpty)
    }

    @Test func duplicateDefaultIsDeduplicated() {
        let active = ParallelModelSelection.activeModels(defaultModel: "m01", enabled: ["m01", "m02"])
        #expect(active == ["m01", "m02"])
    }
}
