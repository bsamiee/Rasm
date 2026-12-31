internal import Foundation
internal import Metal
internal import Rendering
internal import Testing

@testable internal import Materials

// --- [FIXTURES] ------------------------------------------------------------------------

let sheetRoughness = "formed[0].roughness"

extension MaterialLibrary {
    static func built(for queue: (any MTL4CommandQueue)? = nil) throws -> MaterialLibrary {
        let path = try #require(ProcessInfo.processInfo.environment["MATERIALS_LIBRARY"])
        return try MaterialLibrary(folder: URL(filePath: path, directoryHint: .isDirectory), queue: queue)
    }

    func sheet(_ edits: MaterialDesign.Edit...) throws -> MaterialDesign {
        try MaterialDesign(stage: "material_texture", preset: "photograph", in: self).applying([.field("across", .ramp(from: .zero, to: SIMD3(1, 0, 0)))] + edits)
    }
}
