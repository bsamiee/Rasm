internal import Foundation
internal import MaterialsLayout
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing
internal import simd

@testable internal import Materials

// --- [TYPES] ---------------------------------------------------------------------------

private enum Delivery {
    static let library = folder("MATERIALS_LIBRARY")
    static let files = folder("MATERIALS_FILES")
    static let texels = files == nil ? 512 : 4096

    private static func folder(_ name: String) -> URL? { ProcessInfo.processInfo.environment[name].map { path in URL(filePath: path, directoryHint: .isDirectory) } }

    static func vase(columns: Int = 96, rows: Int = 64) -> MaterialScene.Mesh {
        let cells = (0..<rows).flatMap { row in (0..<columns).map { column in SIMD2(column, row) } }
        let steps = [SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 0), SIMD2(1, 1), SIMD2(0, 1)]
        let places = cells.flatMap { cell in steps.map { step in SIMD2<Float>(cell &+ step) / SIMD2(Float(columns), Float(rows)) } }
        let points = places.map { place in
            let (turn, radius) = (2 * Float.pi * place.x, 0.06 + 0.03 * sin(5 * place.y))
            return packed_float3(x: radius * sin(turn), y: 0.3 * place.y, z: radius * cos(turn))
        }
        let normals = places.map { place in
            let turn = 2 * Float.pi * place.x
            return packed_float3(simd_normalize(SIMD3(sin(turn), -0.5 * cos(5 * place.y), cos(turn))))
        }
        return MaterialScene.Mesh(
            points, triangles: points.indices.map { index in UInt32(index) }, normals: normals, coordinates: places.map { place in packed_float2(x: place.x, y: place.y) })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .temporaryFolder, .enabled(if: Delivery.library != nil)) struct MaterialDeliveryTests {
    private let library: MaterialLibrary
    private let design: MaterialDesign
    private let folder: URL

    init() throws {
        library = try MaterialLibrary(folder: try #require(Delivery.library), queue: try GPU.current.queue)
        design = try MaterialDesign(try #require(library.chains["glazed_header_brick"]).text, in: library)
        folder = try Delivery.files ?? TemporaryFolder.current.url
    }

    @Test func aDesignOpensAgainWithNoDifference() throws {
        let url = folder.appending(component: "brick.json")
        try design.write(to: url)
        let changes = try MaterialDesign(contentsOf: url, in: library).changes(from: design)
        #expect(changes == [])
    }

    @Test func aRepeatingWallLeavesInEveryFormat() async throws {
        let program = try await MaterialProgram(design)
        let bake = try MaterialBake(program, over: program.domain(texels: SIMD2(repeating: Delivery.texels)))
        let profile = try #require(library.profiles["unreal"])
        let properties = folder.appending(component: "brick.exr")
        let set = try await bake.write(profile, to: folder, named: "brick")
        try await bake.writeProperties(to: properties)
        let model = try await bake.writeGltf(to: folder.appending(component: "brick.glb"))
        let stage = try await bake.writeUsd(to: folder.appending(component: "brick.usdz"))
        let absent = (set + [properties] + model + stage).filter { url in !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }
        #expect(set.count == profile.files.count)
        #expect(absent == [])
    }

    @Test func aPatternCrossesTheSeamOfAVaseAsItCrossesTheRest() async throws {
        let (vase, side) = (Delivery.vase(), Delivery.texels / 2)
        let bake = try await MaterialBake(MaterialProgram(design), over: library.domain(over: vase, texels: SIMD2(repeating: side)))
        _ = try await bake.writeGltf(to: folder.appending(component: "vase.glb"), on: .mesh(vase))
        _ = try await bake.writeUsd(to: folder.appending(component: "vase.usdz"), on: .mesh(vase))
        var steps = [Float](repeating: 0, count: side)
        try await bake.bands(of: [.color]) { band in
            let colors = band.values[.color] ?? []
            colors.indices.forEach { texel in
                let column = texel % side
                steps[column] += simd_reduce_add(simd_abs(colors[texel] - colors[texel - column + (column + 1) % side]))
            }
        }
        let widest = steps.dropLast().max() ?? 0
        #expect(widest > 0)
        #expect(steps[side - 1] <= widest)
    }
}
