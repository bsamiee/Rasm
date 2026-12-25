internal import CustomDump
internal import EffectsLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing
internal import simd

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.metal4) struct DistanceFieldTests {
    private static let masks: [(width: Int, height: Int, seeds: [Int])] = [(1, 1, []), (1, 1, [0]), (3, 2, []), (3, 2, [5]), (5, 3, [1, 11])]

    private static func signedDistances(_ foreground: [Bool], width: Int) -> [Float] {
        let height = foreground.count / width
        return foreground.indices.map { index in
            let squares = foreground.indices.lazy.filter { foreground[$0] != foreground[index] }.map { other in
                let (dx, dy) = (index % width - other % width, index / width - other / width)
                return dx * dx + dy * dy
            }
            return (foreground[index] ? -1 : 1) * Float(squares.min() ?? (width * width + height * height)).squareRoot()
        }
    }

    private func encoded(into target: any MTLTexture, _ encode: (inout PassGraph) throws(RenderingError) -> Void) async throws -> [SIMD4<Float>] {
        let ring = try FrameRing(device: target.device, depth: .double)
        let submission = try await ring.submit(encode: encode)
        _ = try await ring.awaitCompletion(submission)
        return try target.texels(as: SIMD4<Float>.self)
    }

    @Test(arguments: Self.masks, [MTLPixelFormat.r8Unorm, .rgba32Float]) func aMaskAndACutOutMeasureToTheNearestOppositeTexel(
        mask: (width: Int, height: Int, seeds: [Int]), format: MTLPixelFormat
    ) async throws {
        let device = try MetalDevice.current
        let (width, height, seeds) = mask
        let covered: (Int, Int) -> Bool = { x, y in seeds.contains(y * width + x) }
        let source =
            try format == .r8Unorm
            ? device.makeTexture(width: width, height: height, pixelFormat: format) { x, y in covered(x, y) ? UInt8.max : 0 }
            : device.makeTexture(width: width, height: height, pixelFormat: format) { x, y in covered(x, y) ? SIMD4<Float>(0, 0, 0, 1) : SIMD4<Float>(1, 0, 0, 0.5) }
        let output = try device.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite])
        let measured = try await encoded(into: output) { graph throws(RenderingError) in
            try FieldImageEffect.signedDistance().encode(source: source, destination: output, context: .idle, budget: .full, session: ComputeEffectSession(device: device), into: &graph)
        }
        let expected = Self.signedDistances((0..<(width * height)).map(seeds.contains), width: width).map { SIMD4($0, max(0, $0), max(0, -$0), 1) }
        expectNoDifference(measured.snapped(to: expected, within: 0.002), expected)
    }

    @Test func aLayerShapeWithANotchAndAHoleMeasuresToItsOutlineAndPointsAwayFromIt() async throws {
        let device = try MetalDevice.current
        let (width, height) = (41, 27)
        let foreground = (0..<(width * height)).map { index in
            let (x, y) = (index % width, index / width)
            let body = (6..<29).contains(x) && (4..<22).contains(y)
            let notch = (21..<29).contains(x) && (14..<22).contains(y)
            let hole = (12..<16).contains(x) && (9..<13).contains(y)
            return body && !notch && !hole
        }
        let source = try device.makeTexture(width: width, height: height) { x, y in foreground[y * width + x] ? SIMD4<UInt8>(0, 0, 255, 255) : .zero }
        let field = try device.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite])
        let offsets = try device.buffer(of: SIMD2<UInt16>.self, count: foreground.count)
        let sites = try device.buffer(of: SIMD2<UInt16>.self, count: 2 * foreground.count)
        let edges = EdtRecord(width: UInt32(width), height: UInt32(height), alphaThreshold: 0.5, invertMask: 0)
        let measured = try await encoded(into: field) { graph throws(RenderingError) in
            try EffectLibrary.encode(
                [
                    EffectLibrary.pass("edt_row_pass", textures: [source], buffers: [.value(edges), .buffer(offsets)], grid: .threads(MTLSize(width: height, height: 2, depth: 1))),
                    EffectLibrary.pass("edt_col_pass", textures: [field], buffers: [.value(edges), .buffer(offsets), .buffer(sites)], grid: .threads(MTLSize(width: width, height: 2, depth: 1)))
                ], into: &graph)
        }
        let expected = Self.signedDistances(foreground, width: width).map { SIMD2($0 - ($0 < 0 ? -0.5 : 0.5), 1) }
        expectNoDifference(measured.map { SIMD2($0.x, simd_length(SIMD2($0.y, $0.z))) }.snapped(to: expected, within: 1e-4), expected)

        let normals: [(x: Int, y: Int, normal: SIMD2<Float>)] = [(9, 2, SIMD2(0, -1)), (4, 7, SIMD2(-1, 0)), (12, 10, SIMD2(1, 0)), (6, 16, SIMD2(-1, 0)), (25, 12, SIMD2(0, 1))]
        expectNoDifference(normals.map { measured[$0.y * width + $0.x] }.map { SIMD2($0.y, $0.z) }.snapped(to: normals.map(\.normal), within: 1e-4), normals.map(\.normal))
    }
}
