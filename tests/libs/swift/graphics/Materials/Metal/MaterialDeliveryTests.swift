internal import CustomDump
internal import Fixtures
internal import Foundation
internal import ImageIO
internal import MaterialsLayout
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing
internal import simd

@testable internal import Materials

// --- [FIXTURES] ------------------------------------------------------------------------

extension MaterialScene.Mesh {
    fileprivate static let vase = {
        let (columns, rows) = (96, 64)
        let steps = [SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 0), SIMD2(1, 1), SIMD2(0, 1)]
        let places = (0..<(rows * columns)).flatMap { cell in steps.map { step in SIMD2<Float>(SIMD2(cell % columns, cell / columns) &+ step) / SIMD2(Float(columns), Float(rows)) } }
        let points = places.map { place in
            let (turn, radius) = (2 * Float.pi * place.x, 0.06 + 0.03 * sin(5 * place.y))
            return packed_float3(x: radius * sin(turn), y: 0.3 * place.y, z: radius * cos(turn))
        }
        let normals = places.map { place in
            let turn = 2 * Float.pi * place.x
            return packed_float3(simd_normalize(SIMD3(sin(turn), -0.5 * cos(5 * place.y), cos(turn))))
        }
        return Self(points, triangles: points.indices.map { index in UInt32(index) }, normals: normals, coordinates: places.map { place in packed_float2(x: place.x, y: place.y) })
    }()
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .temporaryFolder) struct MaterialDeliveryTests {
    private let library: MaterialLibrary
    private let folder: URL

    init() throws { (library, folder) = try (.built(for: GPU.current.queue), TemporaryFolder.current.url) }

    private var brick: MaterialDesign { get throws { try MaterialDesign(#require(library.chains["glazed_header_brick"]).text, in: library) } }

    private func bake(_ design: MaterialDesign, spanning width: Float = 0, texels: Int = 256) async throws -> MaterialBake {
        let program = try await design.program
        return try MaterialBake(program, over: program.domain(spanning: width, texels: SIMD2(repeating: texels)))
    }

    // --- [COMPILATION]

    @Test func readersOfADesignShareTheCompilationOneOfThemLeaves() async throws {
        let design = try library.sheet()
        let preview = Task { try await design.program }
        let export = Task { try await design.program }
        preview.cancel()
        let made = try await export.value
        _ = await preview.result
        let again = try await design.program
        #expect(again === made)
    }

    // --- [TEXTURE_SETS]

    @Test(
        arguments: [([1], ["Tint"], .kept), ([1, 3], ["Tint"], .approximated), ([1, 3], ["Tint", "Weight"], .kept), ([0, 1, 2, 3], ["Roughness"], .dropped)]
            as [([Int], [String], MaterialDelivery.Fidelity)]) func aSetKeepsWhatItsFilesAndItsConstantsHoldTogether(
            varying lanes: [Int], files: [String], fidelity: MaterialDelivery.Fidelity
        ) async throws
    {
        let known: [TextureProfile.File] = [
            .init("Tint", [.init(.fuzz, index: 1)], isColor: true, depth: .sixteen), .init("Weight", [.init(.fuzz, index: 3)]), .init("Roughness", [.init(.specular_roughness)])
        ]
        let sheet = try library.sheet(.set("formed[0].fuzz", 0.2, 0.5, 0.6, 0.4)).applying(lanes.map { lane in .follow("formed[0].fuzz[\(lane)]", "across") })
        let outcomes = try await bake(sheet, spanning: 1, texels: 64).outcomes(in: TextureProfile("Sheet", known.filter { file in files.contains(file.suffix) }))
        #expect(outcomes.first { outcome in outcome.property == .fuzz }?.rule.fidelity == fidelity)
    }

    @Test func aFileHoldsTheValueOfItsLaneAwayFromTheSeam() async throws {
        let side = 64
        let sheet = try library.sheet(.set("formed[0].fuzz", 0.2, 0.5, 0.6, 0.4), .follow("formed[0].fuzz[1]", "across"))
        let profile = TextureProfile("Sheet", [.init("Tint", [.init(.fuzz, index: 1)])])
        let file = try #require(try await bake(sheet, spanning: 1, texels: side).write(profile, to: folder, named: "sheet").first)
        let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
        let picture = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let bytes = try #require(picture.dataProvider?.data) as Data
        try #require([picture.width, picture.height, picture.bitsPerPixel] == [side, side, 8])
        let wrong = (side / 4..<3 * side / 4).filter { column in
            let wanted = 255 * (Float(column) + 0.5) / Float(side)
            return (0..<side).contains { row in abs(Float(bytes[row * picture.bytesPerRow + column]) - wanted) > 1 }
        }
        expectNoDifference(wrong, [])
    }

    @Test func aSetLeavesAFilePerRowAndReportsItsProgressOnceToTheEnd() async throws {
        let profile = try #require(library.profiles["unreal"])
        let steps = Recorded<Double>()
        let files = try await bake(brick).write(profile, to: folder, named: "brick") { step in steps.append(step) }
        expectNoDifference(files.map(\.lastPathComponent), profile.files.map { file in "brick_\(file.suffix).png" })
        expectNoDifference(files.filter { file in !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) }, [])
        #expect(zip(steps.elements, steps.elements.dropFirst()).allSatisfy { earlier, later in earlier < later })
        #expect(steps.elements.last == 1)
    }

    // --- [DOCUMENTS]

    @Test(arguments: [("exr", true), ("glb", true), ("gltf", false), ("mtlx", false), ("usda", false), ("usdz", true)]) func aWallLeavesInEveryFormatWithItsDocumentFirst(
        kind: String, isPackage: Bool
    ) async throws {
        let files = try await bake(brick).write(to: folder.appending(component: "brick.\(kind)"))
        #expect(files.first?.lastPathComponent == "brick.\(kind)")
        #expect((files.count == 1) == isPackage)
        expectNoDifference(files.filter { file in !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) }, [])
    }

    // --- [COMPARISON]

    @Test func aMaterialDiffersNowhereFromItselfAndEverywhereFromAnotherColor() async throws {
        let side = 64
        let (white, tinted) = (try library.sheet(), try library.sheet(.set("formed[0].color", 0.2, 0.5, 0.6, 1)))
        let bake = try await bake(white, spanning: 1, texels: side)
        let map = try bake.texture(of: 0..<side)
        let (same, other) = (try await bake.compare(to: white.program, into: map), try await bake.compare(to: tinted.program, into: map))
        expectNoDifference([same.marked, same.covered], [0, UInt32(side * side)])
        expectNoDifference([other.marked, other.covered], [UInt32(side * side), UInt32(side * side)])
        #expect(other.greatest > 1)
    }

    // --- [MESHES]

    @Test func aPatternCrossesTheSeamOfAVaseAsItCrossesTheRest() async throws {
        let side = 256
        let bake = try await MaterialBake(brick.program, over: library.domain(over: .vase, texels: SIMD2(repeating: side)))
        let picture = try bake.texture(of: 0..<side)
        try await bake.write(.init(planes: [.init(.color, into: picture)]))
        let colors = try picture.raster(.rgba32)
        let steps = (0..<side).map { column in (0..<side).reduce(Float.zero) { total, row in total + simd_reduce_add(simd_abs(colors[column, row] - colors[(column + 1) % side, row])) } }
        let widest = try #require(steps.dropLast().max())
        #expect(widest > 0)
        #expect(steps[side - 1] <= widest)
        _ = try await bake.write(to: folder.appending(component: "vase.glb"), on: .mesh(.vase))
    }

    @Test func aTileThatIsNoNumberIsRefused() async { await #expect(throws: RenderingError.self) { try await library.domain(over: .vase, texels: SIMD2(repeating: 64), tile: SIMD2(.nan, 0)) } }
}
