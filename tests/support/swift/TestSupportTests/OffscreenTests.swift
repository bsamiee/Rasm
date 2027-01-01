internal import AppKit
internal import CustomDump
internal import Fixtures
internal import SwiftUI
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct OffscreenTests {
    @MainActor @Test(arguments: [(ColorScheme.dark, NSAppearance.Name.aqua, SIMD4<UInt8>(255, 255, 255, 255)), (.light, .darkAqua, SIMD4(0, 0, 0, 255))]) func aCaptureTakesTheAppearanceItStates(
        scheme: ColorScheme, surrounding: NSAppearance.Name, ink: SIMD4<UInt8>
    ) throws {
        let offscreen = Offscreen(scale: 1.5, colorScheme: scheme)
        let dynamic = NSColor(name: nil) { appearance in appearance.name == .darkAqua ? .white : .black }
        let view = HStack(spacing: 0) {
            Color(nsColor: dynamic)
            Color.clear
        }
        var captures: [Result<Raster<SIMD4<UInt8>>, any Error>] = []
        try #require(NSAppearance(named: surrounding)).performAsCurrentDrawingAppearance {
            let size = CGSize(width: 12, height: 5)
            captures = [Result { try offscreen.raster(of: view, size: size) }, Result { try offscreen.raster(of: offscreen.host(view, size: size)) }]
        }
        let expected = Raster(width: 18, height: 8) { x, _ in x < 9 ? ink : .zero }
        let rasters = try captures.map { capture in try capture.get() }
        expectNoDifference(rasters, [expected, expected])
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func aWindowTakesTitleAndInsetsAndStaysOffTheDesktop() async throws {
        let size = CGSize(width: 300, height: 200)
        let (layouts, layout) = AsyncStream<Bool>.makeStream()
        let content = GeometryReader { geometry in Color.white.onChange(of: geometry.size.width == size.width && geometry.safeAreaInsets.top > 0, initial: true) { _, ready in layout.yield(ready) } }
        try await Offscreen().withWindow(content.navigationTitle("Ledger"), size: CGSize(width: 240, height: 120)) { window in
            window.setFrame(CGRect(origin: CGPoint(x: 40, y: 40), size: size), display: true)
            try #require(await layouts.contains(true), "The resized view never received the title bar inset")
            window.layoutIfNeeded()
            #expect(window.title == "Ledger")
            #expect(window.frame.size == size)
            #expect(window.screen == nil)
            #expect(window.isKeyWindow == false)
            #expect(window.isMainWindow == false)
            let picture = try Offscreen(scale: 1).raster(of: #require(window.contentView))
            #expect(picture.width == Int(size.width))
            #expect(picture.height == Int(size.height))
            let center = picture[picture.width / 2, picture.height / 2]
            let white = SIMD4<UInt8>(repeating: .max)
            #expect(center == white)
        }
    }
}
