internal import CoreGraphics
internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import Viewport
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let boxesAcross = 64

private func box(_ low: SIMD3<Float>, width: Float, on device: any MTLDevice) async throws(RenderingError) -> SurfaceMesh {
    let faces: [[UInt32]] = [[0, 2, 3, 1], [4, 5, 7, 6], [0, 1, 5, 4], [2, 6, 7, 3], [0, 4, 6, 2], [1, 3, 7, 5]]
    let positions = (0..<8).map { corner in low + width * SIMD3(Float(corner & 1), Float(corner >> 1 & 1), Float(corner >> 2 & 1)) }
    return try await SurfaceMesh(positions: .single(positions), triangles: faces.flatMap { face in [0, 1, 2, 0, 2, 3].map { corner in face[corner] } }, on: device)
}

private func grid(of mesh: SurfaceMesh) -> ModelScene {
    let objects = (0..<(boxesAcross * boxesAcross)).map { index in
        let place = SIMD3<Double>(Double(index % boxesAcross), Double(index / boxesAcross), 0)
        return ModelObject(id: index, mesh: mesh, transform: simd_double4x4(translation: place), materials: [index % 12])
    }
    let materials = (0..<12).map { index in ModelMaterial(id: index, color: SIMD4(Float(index) / 11, 0.6, 1 - Float(index) / 11, 0.5)) }
    return ModelScene(objects, materials: materials)
}

private func pose(shift: Double) throws(RenderingError) -> CameraPose {
    let middle = SIMD3<Double>(Double(boxesAcross) / 2 + shift, Double(boxesAcross) / 2, 0)
    return switch CameraPose(eye: middle + SIMD3(0, 0, 10), target: middle, up: SIMD3(0, 1, 0), lens: .parallel(height: Double(boxesAcross))) {
    case let pose?: pose
    case nil: throw RenderingError.unmet(.parameters)
    }
}

private func section() throws(RenderingError) -> ModelSection {
    let level = ModelPlane(origin: SIMD3(0, 0, 0.25), normal: SIMD3(0, 0, 1))
    let side = ModelPlane(origin: SIMD3(0, 48.75, 0), normal: SIMD3(0, 1, 0))
    return ModelSection([level, side].compactMap(\.self))
}

extension simd_double4x4 { fileprivate init(translation: SIMD3<Double>) { self.init(columns: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(translation, 1))) } }

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerModels() {
    let styles: KeyValuePairs<String, (style: @Sendable () throws(RenderingError) -> ModelStyle, share: ClosedRange<Float>)> = [
        "surfaces": ({ () throws(RenderingError) in ModelStyle() }, 0.2...0.5),
        "section": ({ () throws(RenderingError) in ModelStyle(surface: .plain, section: try section()) }, 0.05...0.5),
        "xray": ({ () throws(RenderingError) in ModelStyle(layers: [.xray]) }, 0.2...0.5), "glass": ({ () throws(RenderingError) in ModelStyle(layers: [.glass]) }, 0.2...0.5)
    ]
    styles.forEach { name, stated in
        registerMetalWorkload("ModelScene.encode", tags: ["style": name, "objects": "\(boxesAcross * boxesAcross)"], at: Resolution(width: 1_024, height: 1_024)) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let scene = grid(of: try await box(SIMD3(0.25, 0.25, 0), width: 0.5, on: output.device))
            let (style, poses) = try (stated.style(), [pose(shift: 0), pose(shift: 0.25)])
            let session = ComputeEffectSession(device: output.device)
            return Workload(into: output) { step, graph throws(RenderingError) in
                try scene.encode(style, from: poses[cycling: step], into: EffectTextures(destination: output, session: session), in: EffectFrame(covering: output), graph: &graph)
            } answer: { _, picture in
                [Claim("share of the page the boxes cover, a quarter of it by their size", picture.share { texel in texel.w > 0.004 }, in: stated.share)]
            }
        }
    }
}
