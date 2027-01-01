internal import CasePathsCore
internal import CustomDump
internal import Encoding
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

@Suite(.gpu) struct MaterialDeliveryTests {
    private let library: MaterialLibrary

    init() throws { library = try .built(for: GPU.current.queue) }

    private var brick: MaterialDesign { get throws { try MaterialDesign(#require(library.chains["glazed_header_brick"]).text, in: library) } }

    private func bake(_ design: MaterialDesign, spanning width: Float = 0, texels: Int = 256) async throws -> MaterialBake {
        let program = try await design.program
        return try MaterialBake(program, over: program.domain(spanning: width, texels: SIMD2(repeating: texels)))
    }

    // --- [COMPILATION]

    @Test func readersOfADesignShareTheCompilationOneOfThemLeaves() async throws {
        let design = try library.sheet()
        let executor = ManualExecutor()
        let preview = Task(executorPreference: executor) { try await design.program }
        let export = Task(executorPreference: executor) { try await design.program }
        executor.runUntilIdle(limit: 2)
        preview.cancel()
        executor.release()
        let made = try await export.value
        await #expect(throws: RenderingError.cancelled) { try await preview.value }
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

    @Test(.temporaryFolder) func aFileHoldsTheValueOfItsLaneAwayFromTheSeam() async throws {
        let side = 64
        let sheet = try library.sheet(.set("formed[0].fuzz", 0.2, 0.5, 0.6, 0.4), .follow("formed[0].fuzz[1]", "across"))
        let profile = TextureProfile("Sheet", [.init("Tint", [.init(.fuzz, index: 1)])])
        let file = try #require(try await bake(sheet, spanning: 1, texels: side).write(profile, to: TemporaryFolder.current.url, named: "sheet").first)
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

    @Test(.temporaryFolder) func aSetLeavesAFilePerRowAndReportsItsProgressOnceToTheEnd() async throws {
        let profile = try #require(library.profiles["unreal"])
        let steps = Recorded<Double>()
        let files = try await bake(brick).write(profile, to: TemporaryFolder.current.url, named: "brick") { step in steps.append(step) }
        expectNoDifference(files.map(\.lastPathComponent), profile.files.map { file in "brick_\(file.suffix).png" })
        let pictures = try files.map { file in try #require(CGImageSourceCreateWithURL(file as CFURL, nil)) }
        #expect(pictures.allSatisfy { source in CGImageSourceGetCount(source) == 1 })
        #expect(zip(steps.elements, steps.elements.dropFirst()).allSatisfy { earlier, later in earlier < later })
        #expect(steps.elements.last == 1)
    }

    // --- [DOCUMENTS]

    private static let binaryGLTF = Array("glTF".utf8) + [2, 0, 0, 0]

    @Test(
        .temporaryFolder,
        arguments: [
            ("exr", true, [0x76, 0x2F, 0x31, 0x01], .anchored), ("glb", true, binaryGLTF, .anchored), ("mtlx", false, Array("<materialx".utf8), []), ("usda", false, Array("#usda ".utf8), .anchored),
            ("usdc", false, Array("PXR-USDC".utf8), .anchored), ("usdz", true, [0x50, 0x4B, 3, 4], .anchored)
        ] as [(String, Bool, [UInt8], Data.SearchOptions)]) func aWallLeavesInEveryFormatWithItsDocumentFirst(
            kind: String, isPackage: Bool, signature: [UInt8], options: Data.SearchOptions
        ) async throws
    {
        let destination = try TemporaryFolder.current.url.appending(component: "brick.\(kind)")
        let files = try await bake(brick).write(to: destination)
        let document = try #require(files.first)
        #expect(document.lastPathComponent == destination.lastPathComponent)
        #expect((files.count == 1) == isPackage)
        let empty = try files.filter { file in try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == 0 }
        #expect(empty == [])
        let data = try Data(contentsOf: document)
        #expect(data.range(of: Data(signature), options: options) != nil)
    }

    @Test(.temporaryFolder) func aGltfWallNamesEachCompanionInDeliveryOrder() async throws {
        let destination = try TemporaryFolder.current.url.appending(component: "brick.gltf")
        let files = try await bake(brick).write(to: destination)
        let json = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: destination))
        #expect(json["asset"]?["version"] == .string("2.0"))
        #expect(json["materials"]?.array?.count == 1)
        let images = try #require(json["images"]?.array)
        let buffers = try #require(json["buffers"]?.array)
        try #require(!images.isEmpty)
        try #require(buffers.count == 1)
        let companions = try (images + buffers).map { entry in try #require(entry["uri"]?.string) }
        expectNoDifference(files.map(\.lastPathComponent), [destination.lastPathComponent] + companions)
        let sizes = try files.map { file in try #require(file.resourceValues(forKeys: [.fileSizeKey]).fileSize) }
        #expect(sizes.allSatisfy { $0 > 0 })
        #expect(buffers[0]["byteLength"] == sizes.last.map { size in .integer(Int128(size)) })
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

    @Test(arguments: [("width", SIMD2(Int.max, 1)), ("height", SIMD2(1, Int.max))]) func aDomainKeepsItsExtentUntilTheNativeRecordRefusesIt(place: String, size: SIMD2<Int>) async throws {
        let program = try await library.sheet().program
        let domain = program.domain(texels: size)
        #expect(SIMD2(domain.width, domain.height) == size)
        let refusal = try #require(throws: RenderingError.self) { try MaterialBake(program, over: domain) }.refusal
        #expect(refusal?.place == place)
        #expect(refusal?.reason == .outside(0...Double(UInt32.max)))
    }

    @Test(.temporaryFolder) func aPatternCrossesTheSeamOfAVaseAsItCrossesTheRest() async throws {
        let side = 256
        let bake = try await MaterialBake(brick.program, over: library.domain(over: .vase, texels: SIMD2(repeating: side)))
        let picture = try bake.texture(of: 0..<side)
        try await bake.write(.init(planes: [.init(.color, into: picture)]))
        let colors = try picture.raster(.rgba32)
        let steps = (0..<side).map { column in (0..<side).reduce(Float.zero) { total, row in total + simd_reduce_add(simd_abs(colors[column, row] - colors[(column + 1) % side, row])) } }
        let widest = try #require(steps.dropLast().max())
        #expect(widest > 0)
        #expect(steps[side - 1] <= widest)
        let vase = try TemporaryFolder.current.url.appending(component: "vase.glb")
        let files = try await bake.write(to: vase, on: .mesh(.vase))
        #expect(files == [vase])
        let data = try Data(contentsOf: vase)
        #expect(data.starts(with: Self.binaryGLTF))
        #expect(data.contains("\"meshes\"".utf8))
    }

    @Test(arguments: [0, 1], [false, true]) func aChartKeepsItsPaddedBorderAfterTheAtlasIsReleased(tile: Int, onlyLeft: Bool) async throws {
        let positions: [SIMD3<Float>] = [.zero, SIMD3(1, 0, 0), SIMD3(1, 1, 0), SIMD3(0, 1, 0), SIMD3(2, 0, 0), SIMD3(2, 1, 0)]
        let corners = [SIMD2(4, 16), SIMD2(20, 16), SIMD2(20, 32), SIMD2(4, 32), SIMD2(56, 16), SIMD2(56, 32), SIMD2(40, 32), SIMD2(40, 16)]
        let coordinates = [0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7].map { index in packed_float2(x: Float(corners[index].x) / 64 + Float(tile), y: Float(corners[index].y) / 64) }
        let mesh = MaterialScene.Mesh(positions.map { packed_float3($0) }, triangles: [0, 1, 2, 0, 2, 3, 1, 4, 5, 1, 5, 2], coordinates: coordinates, slots: [0, 0, 1, 1])
        let domain = try await library.domain(over: mesh, texels: SIMD2(repeating: 64), padding: 3, tile: SIMD2(Float(tile), 0), slot: onlyLeft ? 0 : .max)
        let charts = try #require(domain.charts).raster(.r32UInt)
        let points = try #require(domain.positions).raster(.rgba32)
        #expect([charts[19, 40], charts[20, 40], charts[30, 40]] == [1, 1, 0])
        #expect((charts[48, 40] == 0) == onlyLeft)
        #expect(points[19, 40].w > 0)
        #expect(points[20, 40].w < 0)
        let bake = try await MaterialBake(library.sheet().program, over: domain)
        let coverage = try bake.texture(of: 0..<64)
        try await bake.write(.init(planes: [.init(.coverage, into: coverage)]))
        let pixels = try coverage.raster(.rgba32)
        #expect(pixels[19, 40].x > 0)
        #expect(pixels[20, 40].x == 0)
    }

    @Test(arguments: [(Float.nan, 0), (0, 32_768)]) func anInvalidTileOrPaddingIsRefused(x: Float, padding: Int) async {
        let refused = await #expect(throws: RenderingError.self) { try await library.domain(over: .vase, texels: SIMD2(repeating: 64), padding: padding, tile: SIMD2(x, 0)) }
        #expect(refused?.refusal?.reason == .invalid)
    }

    @Test func negativePaddingIsNotClampedToZero() async throws {
        let refusal = try await #require(throws: RenderingError.self) { try await library.domain(over: .vase, texels: SIMD2(repeating: 64), padding: -1) }.refusal
        #expect(refusal?.place == "padding")
        #expect(refusal?.reason == .outside(0...Double(UInt32.max)))
        #expect(refusal?.value == -1)
    }
}
