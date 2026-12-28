internal import CoreGraphics
internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import Viewport
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let boxesAcross = 64
private let rowsKept = 49
private let inks = 12

private func box(_ low: SIMD3<Float>, width: Float, on device: any MTLDevice) async throws(RenderingError) -> SurfaceMesh {
    let faces: [[UInt32]] = [[0, 2, 3, 1], [4, 5, 7, 6], [0, 1, 5, 4], [2, 6, 7, 3], [0, 4, 6, 2], [1, 3, 7, 5]]
    let positions = (0..<8).map { corner in low + width * SIMD3(Float(corner & 1), Float(corner >> 1 & 1), Float(corner >> 2 & 1)) }
    return try await SurfaceMesh(positions: .single(positions), triangles: faces.flatMap { face in [0, 1, 2, 0, 2, 3].map { corner in face[corner] } }, on: device)
}

private func grid(of mesh: SurfaceMesh) -> ModelScene {
    let objects = (0..<(boxesAcross * boxesAcross)).map { index in
        let place = SIMD3<Double>(Double(index % boxesAcross), Double(index / boxesAcross), 0)
        return ModelObject(id: index, mesh: mesh, transform: simd_double4x4(translation: place), materials: [index % inks], cutMaterial: inks)
    }
    let materials = (0..<inks).map { index in
        let share = Float(index) / Float(inks - 1)
        return ModelMaterial(id: index, color: SIMD4(share, 0.6, 1 - share, 0.5))
    }
    return ModelScene(objects, materials: materials + [ModelMaterial(id: inks)])
}

private func tubes(_ count: Int) -> [SurfaceTube] {
    var lcg = DeterministicLCG(seed: workloadSeed ^ 0x7700 ^ UInt32(count))
    return (0..<count).map { _ in
        let start = SIMD4<Float>(32 + 28 * lcg.nextSigned(), 32 + 28 * lcg.nextSigned(), 0, 0.3)
        let end = start + SIMD4(4 * lcg.nextSigned(), 4 * lcg.nextSigned(), lcg.nextSigned(), 0)
        let (first, second) = (simd_mix(start, end, SIMD4(repeating: 0.33)) + SIMD4(0, 2, 0, 0.1), simd_mix(start, end, SIMD4(repeating: 0.66)) + SIMD4(0, -2, 0, -0.1))
        return SurfaceTube(start: start, startHandle: first, endHandle: second, end: end, color: SIMD4(0.3 + 0.6 * lcg.nextUnit(), 0.5, 0.8, 1))
    }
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
    let side = ModelPlane(origin: SIMD3(0, Double(rowsKept) - 0.25, 0), normal: SIMD3(0, 1, 0))
    return ModelSection([level, side].compactMap(\.self))
}

extension simd_double4x4 { fileprivate init(translation: SIMD3<Double>) { self.init(columns: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(translation, 1))) } }

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerModels() {
    let styles: KeyValuePairs<String, @Sendable () throws(RenderingError) -> ModelStyle> = [
        "surfaces": { () throws(RenderingError) in ModelStyle() }, "section": { () throws(RenderingError) in ModelStyle(surface: .plain, section: try section()) },
        "shaded": { () throws(RenderingError) in ModelStyle(occlusion: .standard, shadow: SurfaceShadow(toward: SIMD3(0.4, 0.3, 0.9)), reflection: SurfaceReflection()) },
        "xray": { () throws(RenderingError) in ModelStyle(layers: [.xray]) }, "glass": { () throws(RenderingError) in ModelStyle(layers: [.glass]) }
    ]
    styles.forEach { name, styled in
        registerMetalWorkload("ModelScene.encode", tags: ["style": name, "objects": "\(boxesAcross * boxesAcross)"], at: Resolution(width: 1_024, height: 1_024)) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let scene = grid(of: try await box(SIMD3(0.25, 0.25, 0), width: 0.5, on: output.device))
            let (style, poses) = try (styled(), [pose(shift: 0), pose(shift: 0.25)])
            let session = ComputeEffectSession(device: output.device)
            let isCut = !style.section.planes.isEmpty
            let covered = Float(isCut ? rowsKept : boxesAcross) / Float(4 * boxesAcross)
            let filled = isCut ? covered : 0
            return Workload(into: output) { step, graph throws(RenderingError) in
                try scene.encode(style, from: poses[cycling: step], into: EffectTextures(destination: output, session: session), in: EffectFrame(covering: output), graph: &graph)
            } answer: { _, picture in
                [
                    Claim("share of the page the boxes cover", picture.share { texel in texel.w > 0.004 }, in: covered...covered),
                    Claim("share of the page a cut fills", picture.share { texel in texel.w > 0.75 }, in: filled...filled)
                ]
            }
        }
    }

    [64, 512].forEach { count in
        registerMetalWorkload("ModelScene.encode", tags: ["tubes": "\(count)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let scene = ModelScene([ModelObject(id: 0, mesh: try await SurfaceMesh(tubes: tubes(count), on: output.device))])
            let poses = try [pose(shift: 0), pose(shift: 0.25)]
            let session = ComputeEffectSession(device: output.device)
            return Workload(into: output) { step, graph throws(RenderingError) in
                try scene.encode(ModelStyle(), from: poses[cycling: step], into: EffectTextures(destination: output, session: session), in: EffectFrame(covering: output), graph: &graph)
            } answer: { _, picture in
                [picture.drawn(on: 2e-3...0.9)]
            }
        }
    }
}
