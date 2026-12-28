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

private enum Format: String, CaseIterable, Sendable {
    case glb
    case gltf
    case usdz
    case usda
    case mtlx
    case set

    func write(_ bake: MaterialBake, to folder: URL) async throws -> URL {
        let url = folder.appending(component: self == .set ? "again" : "again.\(rawValue)")
        switch self {
        case .glb, .gltf: _ = try await bake.writeGltf(to: url, on: .none)
        case .usdz, .usda: _ = try await bake.writeUsd(to: url, on: .none)
        case .mtlx: _ = try await bake.writeMaterialX(to: url)
        case .set:
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            _ = try await bake.write(try #require(bake.library.profiles["unreal"]), to: url, named: "again")
        }
        return url
    }
}

extension MaterialImport {
    fileprivate var design: MaterialDesign? {
        switch surface {
        case .design(let design): design
        case .maps: nil
        }
    }
}

extension MaterialBake {
    fileprivate func mean(_ property: material_property) async throws -> SIMD4<Float> {
        var sum = SIMD4<Double>.zero
        try await bands(of: [property]) { band in sum += band.values[property]?.reduce(SIMD4<Double>.zero) { held, value in held + SIMD4<Double>(value) } ?? .zero }
        return SIMD4<Float>(sum / Double(domain.width * domain.height))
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

    @Test func aDesignOpensAgainWithNoDifference() async throws {
        let url = folder.appending(component: "brick.json")
        try await design.write(to: url)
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

    @Test(arguments: Format.allCases) fileprivate func anExportOpensAsTheMaterialItLeftAs(format: Format) async throws {
        let program = try await MaterialProgram(design)
        let bake = try MaterialBake(program, over: program.domain(texels: SIMD2(repeating: 256)))
        let url = try await format.write(bake, to: folder)
        let opened = try #require(try await library.materials(contentsOf: url).first)
        let again = try await MaterialProgram(try #require(opened.design))
        let copy = try MaterialBake(again, over: again.domain(spanning: opened.extent.x, texels: SIMD2(repeating: 256)))
        let (color, copied) = try await (bake.mean(.color), copy.mean(.color))
        let (roughness, smoothed) = try await (bake.mean(.joined_roughness), copy.mean(.joined_roughness))
        #expect(abs(opened.extent.x / program.width - 1) < 0.001)
        #expect(simd_reduce_max(simd_abs(color - copied)) < 0.03)
        #expect(abs(roughness.x - smoothed.x) < 0.05)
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
