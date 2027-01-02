internal import CustomDump
internal import Foundation
internal import MaterialsLayout
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Materials

// --- [TESTS] ---------------------------------------------------------------------------

struct MaterialRecordTests {
    @Test(
        arguments: [
            (.conductor, 4, true, [.conductor]), (.base_metalness, 1, true, [.conductor]), (.slope, 2, false, [.slope]), (.sky, 3, true, [.sky]), (.geometry_normal, 3, false, [.slope]),
            (.resolved_roughness, 1, false, [.specular_roughness, .slope_variance]), (.coat_direction, 2, false, [.coat_roughness, .coat_anisotropy, .coat_slope_variance, .coat_slope_covariance]),
            (.color, 4, false, [.base, .conductor, .conductor_weight, .haze, .haze_within, .geometry_opacity])
        ] as [(material_property, UInt32, Bool, [material_property])]) func aChannelSelectsTheStoredTexelRowsItReads(
            property: material_property, lanes: UInt32, stated: Bool, sources: [material_property]
        )
    {
        let rows = sources.reduce(UInt64.zero) { mask, source in mask | (1 << (source.rawValue / 4)) }
        #expect(property.rows == rows)
        #expect(property.lanes == lanes)
        #expect(property.isStated == stated)
    }

    @Test func aViewHoldsItsPackedDirectionsSideBySide() {
        let places = [\.toward, \.up, \.distance, \.share] as [PartialKeyPath<material_view>]
        expectNoDifference(places.map(MemoryLayout<material_view>.offset(of:)), [0, 12, 24, 28])
        #expect(MemoryLayout<material_view>.stride == 32)
        #expect(MemoryLayout<material_view>.alignment == 4)
    }

    @Test(
        arguments: [
            (#"{ "toward": [0, 0, 1], "share": 1 }"#, .face), (#"{ "toward": [-0.27, -0.75, 0.6], "distance": 2.5, "share": 1 }"#, .grazing), (#"{ "toward": [0, 0, 1], "share": 0.18 }"#, .close),
            (#"{ "toward": [-0.56, -0.7, 0.45], "distance": 6, "share": 1 }"#, .corner), ("{}", material_view())
        ] as [(String, material_view)]) func aViewIsWrittenAndReadUnderTheNamesOfItsMembers(text: String, view: material_view) throws
    {
        expectNoDifference(try JSONDecoder().decode(material_view.self, from: Data(text.utf8)), view)
        expectNoDifference(try JSONDecoder().decode(material_view.self, from: JSONEncoder().encode(view)), view)
    }

    @Test func everyFieldASurfaceOffersKnowsWhereItsMembersLie() {
        let fields: [Field] = [.property(.color), .shelter(within: 0.1), .curvature(over: 0.1), .facing(lean: 0.5), .edge(), .pieceSide(facing: 1), .draw(seed: 7)]
        expectNoDifference(fields.map(\.refusals), fields.map { _ in [] })
    }

    @Test func aMaterialLaidOnAnotherKeepsBothTheNumbersFieldsNameThemBy() {
        let (panel, wear) = unsafe (Material(material_panel.self, preset: "birch"), Material(material_dust.self, preset: "ground_in"))
        let worn = panel.weathered(by: wear)
        expectNoDifference([worn, worn.before].map { body in body?.number }, [wear.number, panel.number])
        expectNoDifference([worn, worn.before].map { body in body?.isFormed }, [false, true])
    }

    @Test func facesWhosePicturesRunOppositeWaysKeepAFrameEach() throws {
        let places: [SIMD3<Float>] = [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(-1, 0, 0)]
        let charts: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(1, 0), SIMD2(0, 1), SIMD2(1, 0)]
        let triangles: [UInt32] = [0, 1, 2, 0, 2, 3]
        let coordinates = triangles.map { vertex in packed_float2(x: charts[Int(vertex)].x, y: charts[Int(vertex)].y) }
        let mesh = MaterialScene.Mesh(places.map { place in packed_float3(place) }, triangles: triangles, coordinates: coordinates)
        let vertices = try ShapeVertices(.mesh(mesh), over: MaterialProgram.Domain(placement: material_placement(), width: 1, height: 1), isOriented: true)
        let frames: [SIMD4<Float>] = [SIMD4(1, 0, 0, 1), SIMD4(-1, 0, 0, -1)]
        expectNoDifference(vertices.tangents, frames.flatMap { frame in Array(repeating: frame, count: 3) })
    }

    @Test(.temporaryFolder) func anAdjacentVerifierCannotBorrowTheInstalledReaderOrReachTheMissingListing() async throws {
        let folder = try TemporaryFolder.current.url
        let installed = folder.appending(component: "lib", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: false)
        let name = "lib\(libraryNameForMaterialsLayout)"
        let verify = "uint32_t material_interface_verify(uint64_t digest) { record(\"verify\"); return 0; }"
        let reader = "const void *material_interface_read(void) { record(\"read\"); static void *table[256]; return table; }"
        let complete = try await NativeImage(named: name, in: installed).built(from: verify + reader, defining: [])
        let adjacent = try await NativeImage(named: name, in: folder).built(from: verify, defining: [], reexporting: complete)
        #expect(throws: RenderingError.functionNotFound(["material_interface_read"])) { try MaterialLibrary(folder: folder) }
        #expect(try adjacent.calls == ["open", "verify"])
        #expect(try complete.calls == ["open"])
    }

    @Test(.temporaryFolder) func aFolderWithoutTheLibraryIsRefused() throws {
        let folder = try TemporaryFolder.current.url
        #expect(throws: RenderingError.unavailable(.materials)) { try MaterialLibrary(folder: folder) }
    }
}
