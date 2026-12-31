internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Imaging

// --- [FIXTURES] ------------------------------------------------------------------------

extension [String: FieldPicture] {
    fileprivate func saved(beside url: URL, copies: Bool) async throws(RenderingError) -> [String: String] {
        try await saved(beside: url, copies: copies, by: CIContext(options: [.useSoftwareRenderer: true])) { paths in (paths, "document") }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct DesignFilesTests {
    private let (home, elsewhere, document): (URL, URL, URL)

    init() throws {
        let folder = try TemporaryFolder.current.url
        (home, elsewhere) = (folder.appending(component: "home", directoryHint: .isDirectory), folder.appending(component: "elsewhere", directoryHint: .isDirectory))
        document = home.appending(component: "stone.json")
        try [home, elsewhere].forEach { folder in try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        try Data("inside".utf8).write(to: home.appending(component: "inside.png"))
        try Data("outside".utf8).write(to: elsewhere.appending(component: "outside.png"))
        try FileManager.default.createSymbolicLink(at: home.appending(component: "link.png"), withDestinationURL: elsewhere.appending(component: "outside.png"))
        try FileManager.default.createSymbolicLink(at: home.appending(component: "own.png"), withDestinationURL: home.appending(component: "inside.png"))
        try FileManager.default.createSymbolicLink(at: home.appending(component: "dangling.png"), withDestinationURL: elsewhere.appending(component: "missing.png"))
    }

    @Test func aGatheredDesignStandsOnFilesOfItsOwnFolder() async throws {
        let pictures: [String: FieldPicture] = [
            "a": .file(elsewhere.appending(component: "outside.png")), "b": .file(home.appending(component: "link.png")), "c": .file(home.appending(component: "own.png"))
        ]
        let paths = try await pictures.saved(beside: document, copies: true)
        expectNoDifference(paths, ["a": "stone_1_outside.png", "b": "stone_2_link.png", "c": "inside.png"])
        let moved = elsewhere.appending(component: "moved", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: home, to: moved)
        try FileManager.default.removeItem(at: elsewhere.appending(component: "outside.png"))
        expectNoDifference(try paths.mapValues { path in try String(contentsOf: moved.appending(path: path), encoding: .utf8) }, ["a": "outside", "b": "outside", "c": "inside"])
        expectNoDifference(try String(contentsOf: moved.appending(component: "stone.json"), encoding: .utf8), "document")
    }

    @Test func aDesignSavedInPlaceNamesItsFilesWithoutReadingThem() async throws {
        let pictures: [String: FieldPicture] = ["dangling.png": .file(home.appending(component: "dangling.png")), "other": .file(elsewhere.appending(component: "outside.png"))]
        let paths = try await pictures.saved(beside: document, copies: false)
        expectNoDifference(paths, ["dangling.png": "dangling.png", "other": "../elsewhere/outside.png"])
    }

    @Test func aDrawnPictureIsWrittenAsLinearLightFromItsTopRow() async throws {
        let picture = Raster(width: 2, height: 3) { _, y in y == 0 ? SIMD4<UInt8>(188, 188, 188, 255) : SIMD4(0, 0, 0, 255) }
        let pictures: [String: FieldPicture] = ["drawn": .image(try picture.image())]
        let paths = try await pictures.saved(beside: document, copies: false)
        expectNoDifference(paths, ["drawn": "stone_1.exr"])
        let image = try #require(CIImage(contentsOf: home.appending(component: "stone_1.exr")))
        let pixels = try await CIContext(options: [.useSoftwareRenderer: true]).floatPixels(of: image, in: image.extent)
        let expected = [0.502_886, 0.502_886, 0, 0, 0, 0].map { light in SIMD4<Float>(light, light, light, 1) }
        expectNoDifference(zip(pixels, expected).map { pixel, wanted in pixel.snapped(to: wanted, within: 0.002) }, expected)
    }

    @Test(arguments: [("dangling.png", RenderingError.Refusal.Reason.missing), ("stone.json", .repeated)]) func aFileThatCannotBeGatheredRefusesTheWholeDesign(
        name: String, reason: RenderingError.Refusal.Reason
    ) async throws {
        try Data("kept".utf8).write(to: document)
        let pictures: [String: FieldPicture] = ["a": .file(elsewhere.appending(component: "outside.png")), "b": .file(home.appending(component: name))]
        let refusal = try await #require(throws: RenderingError.self) { try await pictures.saved(beside: document, copies: true) }.refusal
        #expect(refusal?.reason == reason)
        expectNoDifference(try String(contentsOf: document, encoding: .utf8), "kept")
        #expect(!FileManager.default.fileExists(atPath: home.appending(component: "stone_1_outside.png").path(percentEncoded: false)))
    }
}
