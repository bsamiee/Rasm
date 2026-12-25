internal import AppKit
internal import CustomDump
internal import Fixtures
internal import SwiftUI
internal import Synchronization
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

    @MainActor @Test func aWindowTakesTitleAndInsetsAndStaysOffTheDesktop() async throws {
        let insets = Mutex<EdgeInsets?>(nil)
        let content = GeometryReader { geometry in Color.white.onChange(of: geometry.safeAreaInsets, initial: true) { _, found in insets.withLock { held in held = found } } }
        try await Offscreen().withWindow(content.navigationTitle("Ledger"), size: CGSize(width: 240, height: 120)) { window in
            window.setFrame(CGRect(x: 40, y: 40, width: 300, height: 200), display: true)
            #expect(window.title == "Ledger")
            #expect(window.frame.size == CGSize(width: 300, height: 200))
            #expect(window.screen == nil)
            #expect(window.isKeyWindow == false)
            #expect(window.isMainWindow == false)
            let found = insets.withLock(\.self)
            let top = try #require(found, "The view was never laid out").top
            #expect(top > 0, "The title bar covers the view and is no part of its safe area")
            let picture = try Offscreen(scale: 1).raster(of: window)
            #expect(picture.width == 300)
            #expect(picture.height == 200)
        }
    }
}
