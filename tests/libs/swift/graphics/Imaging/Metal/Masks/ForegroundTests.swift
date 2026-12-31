internal import Fixtures
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing

@testable internal import Imaging

// --- [FIXTURES] ------------------------------------------------------------------------

private let side = 256
private let halvings = 1

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ForegroundTests {
    private let foreground = imaging_foreground.hair
    private let renderer: Renderer
    private let picture: any MTLTexture
    private let matte: any MTLTexture

    init() throws {
        let device = try GPU.current.device
        func share(_ x: Int, _ y: Int) -> Float {
            let away = SIMD2(Float(x - side / 2), Float(y - side / 2))
            return min(max((80 - (away * away).sum().squareRoot()) / 8 + 0.5, 0), 1)
        }
        renderer = try Renderer.shared(for: device)
        picture = try device.texture(.rgba32, side, side) { x, y in SIMD4(share(x, y), 0.2 + 0.4 * Float(y) / Float(side), 1 - share(x, y), 1) }
        matte = try device.texture(.r32, side, side, share)
    }

    private func windows(gathering: Bool) throws -> [PictureWindows.Window] {
        let reach = try foreground.reach(size: SIMD2(side, side), halved: halvings, gathering: gathering, beforeScene: false, keepingCoverage: false)
        return try PictureWindows(over: SIMD2(side, side), reading: reach, side: 2 * ((reach.margin?.max() ?? 0) + reach.step - 1) + max(side / 4, reach.step)).windows()
    }

    private func parted(gathers: [PictureWindows.Window], draws: [PictureWindows.Window], at time: Double = 0) async throws -> Raster<SIMD4<Float>> {
        let device = renderer.device
        let output = try device.output(.rgba32, side, side)
        let parts = try ForegroundWindows(size: SIMD2(side, side), halved: halvings, keepingCoverage: false) { size, format throws(RenderingError) in
            try device.texture(width: size.x, height: size.y, format: format)
        }
        let whole = (picture, matte)
        func cut(_ window: PictureWindows.Window, into graph: inout PassGraph) throws(RenderingError) -> (picture: any MTLTexture, matte: any MTLTexture) {
            let picture = try device.texture(width: window.size.x, height: window.size.y, format: .rgba32Float)
            let matte = try device.texture(width: window.size.x, height: window.size.y, format: .r32Float)
            try graph.encode([.copy(from: whole.0, region: window.drawn, to: picture), .copy(from: whole.1, region: window.drawn, to: matte)])
            return (picture, matte)
        }
        _ = try await renderer.offscreen.submit { graph throws(RenderingError) in
            try gathers.forEach { window throws(RenderingError) in
                let part = try cut(window, into: &graph)
                try parts.gather(foreground, of: part.picture, matte: part.matte, over: window, into: &graph)
            }
        }.completion()
        _ = try await renderer.offscreen.submit { graph throws(RenderingError) in
            try draws.forEach { window throws(RenderingError) in
                let part = try cut(window, into: &graph)
                let drawn = try device.texture(width: window.size.x, height: window.size.y, format: .rgba32Float)
                try parts.draw(foreground, of: part.picture, matte: part.matte, before: nil, from: window.origin, at: time, to: drawn, into: &graph)
                try graph.encode([.copy(from: drawn, region: window.shown, to: output, at: window.place)])
            }
        }.completion()
        return try output.raster(.rgba32)
    }

    @Test(arguments: [false, true]) func aCutRequiresACorrespondingGather(atAnotherTime: Bool) async throws {
        let whole = try PictureWindows(over: SIMD2(side, side), reading: .zero).windows()
        await #expect(throws: RenderingError.unmet(.requiredInput)) { try await parted(gathers: atAnotherTime ? whole : [], draws: whole, at: atAnotherTime ? 1 : 0) }
    }

    @Test func aSubjectCutWindowByWindowIsTheOneCutWhole() async throws {
        let (gathers, draws) = try (windows(gathering: true), windows(gathering: false))
        let entire = try PictureWindows(over: SIMD2(side, side), reading: .zero).windows()
        try #require(gathers.count > 1)
        try #require(draws.count > 1)
        try #require(entire.count == 1)
        let (whole, tiled) = try await (parted(gathers: entire, draws: entire), parted(gathers: gathers, draws: draws))
        try tiled.expect(matches: whole, within: (Float(1) / 255).nextDown)
        #expect(whole[side / 2, side / 2].w > 0.99)
        #expect(whole[2, 2].w < 0.01)
    }
}
