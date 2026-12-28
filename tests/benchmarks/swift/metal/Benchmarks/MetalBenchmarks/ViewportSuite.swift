internal import Effects
internal import EffectsLayout
internal import Fixtures
internal import Foundation
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import ReconstructionLayout
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import Vector
internal import VectorLayout
internal import Viewport
internal import ViewportLayout
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let terrainLights: [(toward: SIMD3<Double>, weight: Float)] = [(SIMD3(0.6, 0.5, 0.9), 0.6), (SIMD3(-0.5, 0.4, 0.8), 0.25), (SIMD3(0.1, -0.7, 0.7), 0.15)]

private let textureMaps: KeyValuePairs<String, viewport_texture_map> = ["color": .color, "normal": .normal]

private let pyramidLevels = 5

private let pyramidReductions: KeyValuePairs<String, PyramidReduction> = ["average": .average, "minimum": .minimum, "maximum": .maximum]

private enum DepthStorage: String, CaseIterable, Sendable {
    case float
    case native

    func makeTexture(device: any MTLDevice, resolution: Resolution, camera: Camera, frame: UInt32) async throws(RenderingError) -> any MTLTexture {
        switch self {
        case .float: try depthFloatTexture(device: device, width: resolution.width, height: resolution.height, frame: frame)
        case .native: try await camera.depth(of: worldPositionTexture(device: device, width: resolution.width, height: resolution.height, frame: frame))
        }
    }

    func distanceAtCenter(frame: Int) -> Float {
        switch self {
        case .float: 10 / (100 - 99.9 * (frame == 0 ? 0.425 : 0.555))
        case .native: 3 + 1.5 * sin(frame == 0 ? 0 : 0.35)
        }
    }
}

extension Resolution {
    fileprivate func geometry(on device: any MTLDevice, shift: Float = 0.08) async throws(RenderingError) -> (cameras: [Camera], positions: any MTLTexture, depth: any MTLTexture) {
        let cameras = try [0, shift].map { offset throws(RenderingError) in try defaultViewportCamera(width: width, height: height, shift: offset) }
        let positions = try worldPositionTexture(device: device, width: width, height: height, frame: 0)
        return try await (cameras, positions, cameras[0].depth(of: positions))
    }
}

private struct SurfaceFrame {
    let surface: SurfacePicture
    let floored: SurfacePicture
    let depth: SurfacePicture
    let part: SurfacePicture
    let shade: any MTLTexture
    let scalar: any MTLTexture
    let labels: any MTLTexture
    let sphere: any MTLTexture
    let ramp: any MTLTexture
    let rotation: Float
    let sequence: UInt32
}

private struct Seen {
    let step: Int
    let shade: Picture
    let output: Picture

    var size: SIMD2<Float> { SIMD2(Float(output.texels.width), Float(output.texels.height)) }

    func tone(_ x: Int, _ y: Int) -> SIMD3<Float> { shade[x, y].rgb }

    func normal(_ x: Int, _ y: Int) -> SIMD3<Float> {
        let place = SIMD2(Float(x), Float(y)) / size * 2 - 1
        return simd_normalize(SIMD3(0.35 * sin(3 * place.x + 0.25 * Float(step % 2)), 0.35 * cos(3 * place.y), 1))
    }

    func eye(_ x: Int, _ y: Int) -> SIMD3<Float> {
        let place = (SIMD2(Float(x), Float(y)) + 0.5) / size * 2 - 1
        return simd_normalize(SIMD3(-place.x * size.x / size.y / focalLength, place.y / focalLength, 1))
    }

    func holds(within tolerance: Float, _ color: @escaping @Sendable (_ x: Int, _ y: Int) -> SIMD3<Float>) -> [Claim] { equals(within: tolerance) { _, x, y in color(x, y) }(shade, output) }
}

private struct NamedPass: Sendable {
    let name: String
    var tags: [String: String] = [:]
    let answer: @Sendable (Seen) -> [Claim]
    let draw: @Sendable (SurfaceFrame, any MTLTexture, inout PassGraph) throws(RenderingError) -> Void
}

private let focalLength: Float = 1.732_050_8

private let ground = ModelPlane(origin: SIMD3(0, -1, -4), normal: SIMD3(0, 1, 0), across: SIMD3(1, 0, 0))

private func holding(red: ClosedRange<Float>) -> @Sendable (Seen) -> [Claim] {
    { seen in [Claim("mean of the first channel", seen.output.mean().x, in: red), Claim("detail", seen.output.detail, in: 1e-7...1)] }
}

private func drawing(on share: ClosedRange<Float>) -> @Sendable (Seen) -> [Claim] {
    { seen in [Claim("share of texels drawn on", seen.output.share { texel in texel.w > 0.004 }, in: share), Claim("light", seen.output.light, in: 1e-5...4)] }
}

private func inked(sharp: Float, _ cover: @escaping @Sendable (_ darkness: Float) -> Float) -> @Sendable (Seen) -> [Claim] {
    { seen in
        let expected = seen.shade.mean { texel in
            let darkness = 1 - min(max(simd_dot(texel.rgb, SIMD3(0.2126, 0.7152, 0.0722)), 0), 1)
            return SIMD4(repeating: 0.96 + (0.1 - 0.96) * cover(darkness))
        }
        let pure = seen.output.share { texel in min(abs(texel.x - 0.96), abs(texel.x - 0.1)) < 0.03 }
        return [Claim("mean red against ink laid by the darkness", seen.output.mean().x / expected.x, in: 0.99...1.01), Claim("share of texels that are all ink or all paper", pure, in: sharp...1)]
    }
}

private let visibilityPasses: [NamedPass] = {
    var occlusion = viewport_occlusion.standard
    (occlusion.occlusion.slices, occlusion.occlusion.steps) = (3, 4)
    var shadow = viewport_shadow.contact
    shadow.contact.steps = 8
    let ink = SIMD4<Float>(0.2, 0.75, 1, 0.85)
    return [
        NamedPass(name: "occluded", tags: ["steps": "\(occlusion.occlusion.steps)"], answer: holding(red: 0.05...0.9999)) { [occlusion] view, target, graph throws(RenderingError) in
            var record = occlusion
            record.occlusion.frame = view.sequence
            try graph.encode(view.surface.occluded(record, writing: [.picture: target]))
        },
        NamedPass(name: "shadowed", tags: ["steps": "\(shadow.contact.steps)"], answer: holding(red: 0.05...0.9999)) { [shadow] view, target, graph throws(RenderingError) in
            var record = shadow
            record.seed = view.sequence
            try graph.encode(view.surface.shadowed(record, toward: SIMD3(0.4, 0.7, 0.5), into: target))
        },
        NamedPass(
            name: "relieved",
            answer: { seen in
                let middle = seen.output.texels.width / 2
                return seen.holds(within: 0.004) { x, y in
                    let loss: Float =
                        switch x - middle {
                        case 0..<2: 0.375
                        case 2..<8: 0.375 * 0.45
                        default: 0
                        }
                    return seen.tone(x, y) * exp2(-1.4 * loss)
                }
            }
        ) { view, target, graph throws(RenderingError) in try graph.encode(view.depth.relieved(.edged, over: view.shade, into: target)) },
        NamedPass(name: "hiddenPart", answer: drawing(on: 1e-4...1)) { view, target, graph throws(RenderingError) in
            var record = viewport_marks.hidden
            (record.outline, record.outline_width) = (ink, 3)
            let marks = SurfaceMarks(SurfaceMarks.Row.dots(diameter: 0.7, ink: ink), record: record, tone: .measured(.hidden(behind: view.surface.points)))
            try graph.encode(view.part.inked(marks, into: target, graph: &graph))
        }
    ]
        + [8, 32].map { steps in
            NamedPass(name: "mirrored", tags: ["steps": "\(steps)"], answer: drawing(on: 0.21...0.23)) { view, target, graph throws(RenderingError) in
                var reflection = viewport_reflection.ground
                (reflection.steps, reflection.reflectance, reflection.tolerance) = (Float(steps), 0.75, 0.35)
                try graph.encode(view.floored.mirrored(reflection, on: ground, over: view.shade, into: target))
            }
        }
}()

private func measured(_ name: String, _ measure: SurfaceMeasure, _ range: ClosedRange<Float>, period: Float = 0) -> NamedPass {
    NamedPass(name: "measured", tags: ["measure": name], answer: drawing(on: 0.5...1)) { view, target, graph throws(RenderingError) in
        var scale = ColorScale(range, colors: try defaultVisualizationRamp().stops)
        (scale.scale, scale.opacity) = (scale.scale.banded(into: 12), 0.9)
        scale.scale.period = period
        try view.surface.encode(.measured(measure, scale), into: target, graph: &graph)
    }
}

private let stylePasses: [NamedPass] =
    [
        NamedPass(
            name: "inked", tags: ["style": "hatch"], answer: inked(sharp: 0.3) { darkness in 1 - (1 - 0.86 * simd_smoothstep(0, 1, darkness)) * (1 - 0.86 * simd_smoothstep(0.45, 0.65, darkness)) }
        ) { view, target, graph throws(RenderingError) in
            let rows = SurfaceMarks.Row.hatch(angle: 0.5, wander: 0.2, width: 0.86, crossingFrom: 0.45, over: 0.2, ink: SIMD4(0.1, 0.1, 0.12, 1))
            try graph.encode(view.surface.inked(SurfaceMarks(rows), toned: view.shade, into: target, graph: &graph))
        },
        NamedPass(name: "inked", tags: ["style": "dots"], answer: inked(sharp: 0.15) { darkness in .pi / 4 * simd_smoothstep(0, 1, darkness) }) { view, target, graph throws(RenderingError) in
            let rows = SurfaceMarks.Row.dots(angle: 0.5, diameter: 1, ink: SIMD4(0.1, 0.1, 0.12, 1))
            try graph.encode(view.surface.inked(SurfaceMarks(rows), toned: view.shade, into: target, graph: &graph))
        },
        NamedPass(
            name: "inked", tags: ["style": "grid"],
            answer: { seen in
                let (column, half) = (Int(0.814 * seen.size.x), seen.size.y / 2)
                let (line, between) = (half * (1 + focalLength / 2), half * (1 + focalLength / 1.8))
                let expected = 0.4 * (1 - abs(line - line.rounded(.down) - 0.5))
                return [
                    Claim("opacity on the line 2 m away against the share of it in its texel", seen.output[column, Int(line)].w / expected, in: 0.9...1.1),
                    Claim("opacity between two lines", seen.output[column, Int(between)].w, in: 0...0.001)
                ]
            },
            draw: { view, target, graph throws(RenderingError) in
                let rows = SurfaceMarks.Row.grid(
                    every: 10, minor: SIMD4(0.4, 0.4, 0.45, 0.4), heavy: SIMD4(0.6, 0.6, 0.7, 0.7), horizontal: SIMD4(0.9, 0.2, 0.2, 1), vertical: SIMD4(0.2, 0.85, 0.3, 1), width: 1, heavyWidth: 1.4)
                var record = viewport_marks.grid
                record.reach = 30
                try graph.encode(view.surface.inked(SurfaceMarks(rows, record: record, plane: ground, tone: .full), into: target, graph: &graph))
            }),
        NamedPass(
            name: "toned", tags: ["table": "captured"],
            answer: { seen in
                let turn = 0.4 * Float(seen.step % 2)
                return seen.holds(within: 0.01) { x, y in
                    let (eye, normal) = (seen.eye(x, y), seen.normal(x, y))
                    let right = simd_normalize(SIMD3(1, 0, 0) - eye * eye.x)
                    let (across, up) = (simd_dot(normal, right), simd_dot(normal, simd_cross(eye, right)))
                    let place = SIMD2(across * cos(turn) + up * sin(turn), up * cos(turn) - across * sin(turn))
                    return seen.tone(x, y) * SIMD3((place.x + 1) / 2, (1 - place.y) / 2, 0.5)
                }
            },
            draw: { view, target, graph throws(RenderingError) in
                var record = viewport_tone_table.captured
                record.turn = view.rotation
                try view.surface.encode(.toned(SurfaceTones(record: record, table: view.sphere)), into: target, graph: &graph)
            }),
        NamedPass(
            name: "toned", tags: ["table": "lit"],
            answer: { seen in
                let light = simd_normalize(SIMD3<Float>(0.4, 0.6, 0.7))
                return seen.holds(within: 0.01) { x, y in
                    let (eye, normal) = (seen.eye(x, y), seen.normal(x, y))
                    let place = (simd_dot(normal, light) + 1) / 2
                    let table = SIMD3(0.1 + 0.85 * place, 0.2 + 0.65 * sin(.pi * place), 0.9 - 0.75 * place)
                    return table * (0.6 + 0.4 * seen.tone(x, y)) + 0.5 * pow(max(simd_dot(normal, simd_normalize(light + eye)), 0), 32)
                }
            }, draw: { view, target, graph throws(RenderingError) in try view.surface.encode(.toned(SurfaceTones(record: .lit, table: view.ramp)), into: target, graph: &graph) }),
        measured("slope", .angle(from: SIMD3(0, 1, 0)), 0...(.pi)), measured("aspect", .heading(around: SIMD3(0, 1, 0), from: SIMD3(0, 0, -1)), 0...(2 * .pi), period: 2 * .pi),
        measured("draft", .angle(from: SIMD3(0, -1, 0)), 0...(.pi)),
        NamedPass(name: "measured", tags: ["measure": "reflectionLines"], answer: drawing(on: 0.01...1)) { view, target, graph throws(RenderingError) in
            try view.surface.encode(.measured(.reflection(along: SIMD3(0, 1, 0)), .reflectionLines()), into: target, graph: &graph)
        }
    ]
    + [false, true].map { isLabeled in
        NamedPass(name: "contoured", tags: ["labels": isLabeled ? "on" : "off"], answer: drawing(on: 0.01...1)) { view, target, graph throws(RenderingError) in
            let contours = ColorScale(0...1, colors: try defaultVisualizationRamp().stops).contoured(every: 0.08)
            try graph.encode(contours.pass(view.scalar, around: isLabeled ? view.labels : nil, into: target))
        }
    }

private func flooredSurface(_ resolution: Resolution, frame: UInt32, camera: Camera, on device: any MTLDevice) throws(RenderingError) -> SurfacePicture {
    let (width, height) = (resolution.width, resolution.height)
    let aspect = Float(width) / Float(height)
    let floor = { (x: Int, y: Int) -> SIMD4<Float>? in
        let place = (SIMD2(Float(x), Float(y)) + 0.5) / SIMD2(Float(width), Float(height)) * 2 - 1
        let depth = focalLength / place.y
        return place.y > 0 && depth < -worldPlace(x, y, width: width, height: height, frame: frame).z ? SIMD4(place.x * aspect / focalLength * depth, -1, -depth, 1) : nil
    }
    let positions = try sampledTexture(device: device, width: width, height: height, texels: .rgba32) { x, y in floor(x, y) ?? worldPlace(x, y, width: width, height: height, frame: frame) }
    let normals = try sampledTexture(device: device, width: width, height: height, texels: .rgba32) { x, y in
        floor(x, y).map { _ in SIMD4(0, 1, 0, 1) } ?? SIMD4(worldNormal(x, y, width: width, height: height, frame: frame), 1)
    }
    return SurfacePicture(points: .positions(positions), normals: normals, camera: camera)
}

private let splatCounts: [(count: Int, degree: ViewportGaussian.Harmonics.Degree)] = [(4_096, .linear), (16_384, .cubic)]

private let sunHours: Float = 6

private let measure = Texels<SIMD2<Float>>(.rg32Float)

private func exposedScene(_ resolution: Resolution) async throws(RenderingError) -> (surface: SurfacePicture, rays: SurfaceRays) {
    let renderer = try Renderer.shared
    let rays = try await makeSurfaceRays(renderer: renderer)
    let surface = try SurfacePicture(
        points: .positions(worldPositionTexture(device: renderer.device, width: resolution.width, height: resolution.height, frame: 0)),
        normals: worldNormalTexture(device: renderer.device, width: resolution.width, height: resolution.height, frame: 0),
        camera: defaultViewportCamera(width: resolution.width, height: resolution.height))
    return (surface, rays)
}

private func exposure(_ source: SurfaceExposure.Source, _ reading: viewport_exposure_reading, falloff: Float = 0, sequence: UInt32 = 0) -> SurfaceExposure {
    var record = viewport_exposure.standard
    (record.reading, record.falloff, record.reach, record.sequence) = (reading, falloff, 50, sequence)
    return SurfaceExposure(source, record: record, up: SIMD3(0, 1, 0))
}

private func sunPath(from start: SIMD3<Double>, samples: Int) -> [SurfaceExposure.Sun] {
    (0..<samples).map { index in
        let along = Double(index) / Double(max(1, samples - 1))
        return SurfaceExposure.Sun(toward: simd_mix(start, SIMD3(0.1, 0.8, 0.5), SIMD3(repeating: along)), light: sunHours / Float(samples))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerViewport() {
    registerDaylight()
    registerSurfaces()
    registerGeometry()
    registerRelief()
    registerPictures()
}

private func registerDaylight() {
    registerMetalWorkload("SurfacePicture.exposed", tags: ["light": "sun"]) { resolution async throws(RenderingError) in
        let (surface, rays) = try await exposedScene(resolution)
        let (output, total) = (try resolution.output(measure), try resolution.output(measure))
        return Workload(into: output) { step, graph throws(RenderingError) in
            let sun = SurfaceExposure.Sun(toward: step.isMultiple(of: 2) ? SIMD3(0.4, 0.6, 0.7) : SIMD3(-0.4, 0.7, 0.6))
            try graph.encode(surface.exposed(by: exposure(.suns([sun], angularRadius: 0.02), .shade, sequence: UInt32(step % 2)), through: rays, total: total, into: output))
        } answer: { _, picture in
            [Claim("mean shade", picture.mean().x, in: 0.0001...0.99), Claim("share between none and all of the sun", picture.share { texel in 0...1 ~= texel.x }, in: 1...1)]
        }
    }

    [4, 16].forEach { samples in
        registerMetalWorkload("SurfacePicture.exposed", tags: ["light": "path", "suns": "\(samples)"]) { resolution async throws(RenderingError) in
            let (surface, rays) = try await exposedScene(resolution)
            let (light, output) = (try resolution.output(measure), try resolution.output())
            let totals = try [resolution.output(measure), resolution.output(measure)]
            let colors = ColorScale(0...sunHours, colors: try defaultVisualizationRamp().stops)
            let days = [SIMD3(0.5, 0.4, 0.7), SIMD3(-0.5, 0.4, 0.7)].map { start in exposure(.suns(sunPath(from: start, samples: samples)), .received, falloff: 1) }
            return Workload { step, _, graph throws(RenderingError) in
                let day = days[cycling: step]
                let rounds = try (0..<day.rounds).map { round throws(RenderingError) in
                    try surface.exposed(by: day, round: round, through: rays, adding: round == 0 ? nil : totals[(round + 1) % 2], total: totals[round % 2], into: light)
                }
                try graph.encode(rounds + [colors.pass(light, covering: .y, into: output)])
            } answer: { _, _, read in
                let (energy, map) = (try await read(light), try await read(output))
                return [
                    Claim("mean energy", energy.mean().x, in: 0.001...sunHours),
                    Claim("share of texels within the energy of the whole path", energy.share { texel in -1e-3...(sunHours * 1.001) ~= texel.x }, in: 1...1),
                    Claim("light of the map", map.light, in: 0.05...1)
                ]
            }
        }
    }

    let rays = 8
    registerMetalWorkload("SurfacePicture.exposed", tags: ["light": "sky", "rays": "\(rays)"]) { resolution async throws(RenderingError) in
        let (surface, structure) = try await exposedScene(resolution)
        let (output, total) = (try resolution.output(measure), try resolution.output(measure))
        return Workload(into: output) { step, graph throws(RenderingError) in
            let sky = exposure(.sky(rays: rays, contrast: 0.6), .share, sequence: UInt32(step % 2 * rays))
            try graph.encode(surface.exposed(by: sky, through: structure, total: total, into: output))
        } answer: { _, picture in
            [Claim("mean share of the sky", picture.mean().x, in: 0.001...1), Claim("coverage", picture.mean().y, in: 0.999...1)]
        }
    }
}

private func registerSurfaces() {
    (visibilityPasses + stylePasses).forEach { pass in
        registerMetalWorkload("SurfacePicture.\(pass.name)", tags: pass.tags) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let (device, output) = (surfaces.device, surfaces.output)
            let positions = try resolution.textures(on: device, worldPositionTexture)
            let normals = try resolution.textures(on: device, worldNormalTexture)
            let scalars = try resolution.textures(on: device, scalarR16Texture)
            let labels = try DistancePicture.signed.mask(device: device, width: resolution.width, height: resolution.height, frame: 0)
            let sphere = try sampledTexture(device: device, width: 256, height: 256, texels: .rgba32) { x, y in SIMD4(Float(x) / 255, Float(y) / 255, 0.5, 1) }
            let ramp = try makeRampTexture(device: device)
            let camera = try defaultViewportCamera(width: resolution.width, height: resolution.height)
            let steps = try sampledTexture(device: device, width: resolution.width, height: resolution.height, texels: .rgba32) { x, y in
                let depth: Float = x < resolution.width / 2 ? 2 : 4
                let place = (SIMD2(Float(x), Float(y)) + 0.5) / SIMD2(Float(resolution.width), Float(resolution.height)) * 2 - 1
                return SIMD4(place.x * Float(resolution.width) / Float(resolution.height) / focalLength * depth, -place.y / focalLength * depth, -depth, 1)
            }
            let depth = SurfacePicture(points: .depths(try await camera.depth(of: steps)), camera: camera)
            let floored = try [UInt32(0), 1].map { frame throws(RenderingError) in try flooredSurface(resolution, frame: frame, camera: camera, on: device) }
            return Workload(into: output) { step, graph throws(RenderingError) in
                let shade = surfaces.natural[cycling: step]
                let view = SurfaceFrame(
                    surface: SurfacePicture(points: .positions(positions[cycling: step]), normals: normals[cycling: step], color: shade, camera: camera), floored: floored[cycling: step], depth: depth,
                    part: SurfacePicture(points: .positions(positions[cycling: step + 1]), normals: normals[cycling: step + 1], camera: camera), shade: shade, scalar: scalars[cycling: step],
                    labels: labels, sphere: sphere, ramp: ramp, rotation: Float(step % 2) * 0.4, sequence: UInt32(step % 2))
                try pass.draw(view, output, &graph)
            } answer: { step, picture in
                pass.answer(Seen(step: step, shade: try Picture(surfaces.natural[cycling: step]), output: picture))
            }
        }
    }
}

private func registerGeometry() {
    [512, 4_096].forEach { segmentCount in
        registerMetalWorkload("Viewport.draftingLines", tags: ["segments": "\(segmentCount)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let scene = try await makeLineScene(count: segmentCount, device: output.device)
            let (cameras, _, depth) = try await resolution.geometry(on: output.device)
            let session = ComputeEffectSession(device: output.device)
            var deep = vector_sketch.pencil
            (deep.fading, deep.fading_reach) = (0.5, 4)
            let pen = ModelPen(
                .boundary, visible: ModelPen.Stroke(width: 2, ink: .color(SIMD4(0.95, 0.95, 0.98, 1)), sketch: .pencil),
                hidden: ModelPen.Stroke(ink: .color(SIMD4(0.5, 0.5, 0.6, 0.5)), style: VectorStrokeStyle(dashes: [6, 4], space: .pixels), sketch: deep))
            return Workload(into: output) { step, graph throws(RenderingError) in
                try graph.encode(.render(into: output, load: .clear), label: "Viewport.Cleared")
                try SurfacePicture(points: .depths(depth), camera: cameras[cycling: step]).encode(ModelLines([pen]), of: scene, into: output, session: session, graph: &graph)
            } answer: { _, picture in
                [picture.drawn(on: 0.002...0.95)]
            }
        }
    }

    splatCounts.forEach { row in
        registerMetalWorkload("Viewport.splats", tags: ["splats": "\(row.count)", "harmonics": "sh\(row.degree.rawValue)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let (splats, harmonics) = try makeGaussians(count: row.count, degree: row.degree, device: output.device)
            let (cameras, _, depth) = try await resolution.geometry(on: output.device)
            return Workload(into: output) { step, graph throws(RenderingError) in
                let passes = try splats.splats(colored: .init(harmonics, degree: row.degree), behind: depth, camera: cameras[cycling: step], into: output, load: .clear, in: &graph)
                try graph.encode(passes)
            } answer: { _, picture in
                [picture.drawn(on: 0.02...1)]
            }
        }
    }
}

private func registerRelief() {
    registerMetalWorkload("SurfaceTerrain.surface", tags: ["shade": "hill", "lights": "\(terrainLights.count)"]) { resolution async throws(RenderingError) in
        let output = try resolution.output()
        let colors = ColorScale(0...(.pi / 2), colors: try defaultVisualizationRamp().stops)
        let terrains = try resolution.textures(on: output.device, scalarR16Texture)
        let level = try levelPlane()
        return Workload(into: output) { step, graph throws(RenderingError) in
            let ground = try SurfaceTerrain(terrains[cycling: step], plane: level, cell: .one, rise: 2.5).surface(width: output.width, height: output.height, graph: &graph)
            try ground.encode(.measured(.angle(from: SIMD3(0, 0, 1)), colors, under: .hill(terrainLights)), into: output, graph: &graph)
        } answer: { _, picture in
            [Claim("light", picture.light, in: 0.01...1), Claim("detail", picture.detail, in: 1e-6...0.5)]
        }
    }

    textureMaps.forEach { name, map in
        registerMetalWorkload("SurfacePicture.textured", tags: ["map": name]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let positions = try resolution.textures(on: output.device, worldPositionTexture)
            let normals = try resolution.textures(on: output.device, worldNormalTexture)
            let tile = try naturalTexture(device: output.device, width: 256, height: 256, frame: 0)
            let texture = SurfaceTexture(tile, version: UInt64(workloadSeed), map: map, tile: 0.5, turn: .pi / 12, shifting: 0.8)
            let camera = try defaultViewportCamera(width: resolution.width, height: resolution.height)
            return Workload(into: output) { step, graph throws(RenderingError) in
                let surface = SurfacePicture(points: .positions(positions[cycling: step]), normals: normals[cycling: step], camera: camera)
                try surface.textured([texture], graph: &graph).encode(map == .color ? .plain : .headlit(), into: output, graph: &graph)
            } answer: { _, picture in
                switch map {
                case .color, .opaque: [Claim("light against the picture's", picture.light / (try Picture(tile).light), in: 0.75...1.25)]
                case .normal, .signed_normal: [Claim("light of the relief", picture.light, in: 0.35...1), Claim("detail of the relief", picture.detail, in: 1e-3...1)]
                }
            }
        }
    }

    [64, 512].forEach { curveCount in
        registerMetalWorkload("CurveTubeScene.encode", tags: ["curves": "\(curveCount)"]) { resolution async throws(RenderingError) in
            let renderer = try Renderer.shared
            let output = try resolution.output()
            var lcg = DeterministicLCG(seed: workloadSeed ^ 0x7700 ^ UInt32(curveCount))
            let curves = (0..<curveCount).map { _ -> CubicTube in
                let start = SIMD4<Float>(lcg.nextSigned() * 2, lcg.nextSigned() * 1.2, -3.5 - lcg.nextUnit() * 2, 0.04)
                let end = start + SIMD4(lcg.nextSigned() * 0.8, lcg.nextSigned() * 0.8, lcg.nextSigned() * 0.4, 0)
                let firstHandle = simd_mix(start, end, SIMD4(repeating: 0.33)) + SIMD4(0, 0.25, 0, 0.01)
                let secondHandle = simd_mix(start, end, SIMD4(repeating: 0.66)) + SIMD4(0, -0.25, 0, -0.01)
                return CubicTube(start: start, startHandle: firstHandle, endHandle: secondHandle, end: end, color: SIMD4(0.3 + 0.6 * lcg.nextUnit(), 0.5, 0.8, 1))
            }
            let scene = try await CurveTubeScene.build(curves, using: renderer)
            let origins = try resolution.textures(on: output.device, rayOrigins)
            let directions = try rayDirections(device: output.device, width: resolution.width, height: resolution.height)
            return Workload(into: output) { step, graph throws(RenderingError) in
                try scene.encode(origins: origins[cycling: step], directions: directions, destination: output, distances: 0.05...25, light: simd_normalize(SIMD3(0.5, 0.7, 0.5)), into: &graph)
            } answer: { _, picture in
                [picture.drawn(on: 2e-3...0.9)]
            }
        }
    }
}

private func registerPictures() {
    pyramidReductions.forEach { name, reduction in
        registerMetalWorkload("ComputeEffectSession.pyramid", tags: ["levels": "\(pyramidLevels)", "reduction": name]) { resolution async throws(RenderingError) in
            let device = try Renderer.shared.device
            let sources = try resolution.sources(on: device)
            let session = ComputeEffectSession(device: device)
            return Workload { step, _, graph throws(RenderingError) in
                try session.pyramid(of: sources[cycling: step], levels: pyramidLevels, reduction: reduction, into: &graph)
            } answer: { step, pyramid, read in
                let reduced = { (picture: Picture) -> Float in
                    let reds = picture.texels.values.lazy.map(\.x)
                    return switch reduction {
                    case .minimum: reds.min() ?? .nan
                    case .maximum: reds.max() ?? .nan
                    default: picture.mean().x
                    }
                }
                let whole = reduced(try Picture(sources[cycling: step]))
                return try await read.levels(of: pyramid).enumerated().map { level, picture in
                    Claim("\(name) red of level \(level) against the whole picture's", reduced(picture) / whole, in: 0.985...1.015)
                }
            }
        }
    }

    registerMetalWorkload("SurfacePicture.bounced") { resolution async throws(RenderingError) in
        let surfaces = try sharedSurfaces(resolution)
        let positions = try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
        let normals = try worldNormalTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
        let (camera, stream) = (try defaultViewportCamera(width: resolution.width, height: resolution.height), Pass.Plan.Stream())
        let surface = SurfacePicture(points: .positions(positions), normals: normals, camera: camera)
        return Workload(into: surfaces.output) { step, graph throws(RenderingError) in
            var occlusion = viewport_occlusion.standard
            (occlusion.occlusion.radius, occlusion.occlusion.frame) = (1.2, UInt32(step))
            let passes = try surface.bounced(surfaces.natural[cycling: step], by: occlusion, into: surfaces.output, following: stream, graph: &graph)
            try graph.encode(passes, label: "Viewport.Bounced")
        } answer: { step, picture in
            let lighting = try Picture(surfaces.natural[cycling: step])
            return [Claim("light against the lighting's", picture.light / lighting.light, in: 1e-7...1)]
        }
    }

    DepthStorage.allCases.forEach { storage in
        registerMetalWorkload("Frame_history.plan", tags: ["depth": storage.rawValue]) { resolution async throws(RenderingError) in
            let device = try Renderer.shared.device
            let current = try defaultViewportCamera(width: resolution.width, height: resolution.height)
            let depths = try await [
                storage.makeTexture(device: device, resolution: resolution, camera: current, frame: 0), storage.makeTexture(device: device, resolution: resolution, camera: current, frame: 1)
            ]
            let ids = try objectIDTexture(device: device, width: resolution.width, height: resolution.height, frame: 0)
            let shift: Float = 0.04
            let previous = try defaultViewportCamera(width: resolution.width, height: resolution.height, shift: shift)
            let (motion, reactive) = (try resolution.output(.rg16), try resolution.output(.r16))
            return Workload { step, _, graph throws(RenderingError) in
                let view = try Frame_motion(current, after: previous, covering: motion)
                let objects = (UInt32(0)..<10).map { number in Object_motion(number..<number + 1, previousFromCurrent: matrix_identity_float4x4, reactivity: 0.25) }
                try graph.encode(Frame_history.live.plan(seeing: view, reading: [.depth: depths[cycling: step], .identifiers: ids], moved: objects, writing: [.motion: motion, .reactive: reactive]))
            } answer: { step, _, read in
                let (motion, reactive) = (try await read(motion), try await read(reactive))
                let center = motion[resolution.width / 2, resolution.height / 2]
                let expected = 0.5 * Float(resolution.width) * shift / storage.distanceAtCenter(frame: step % depths.count)
                return [
                    Claim("pixels the center moved across against the camera's shift", center.x / expected, in: 0.98...1.02), Claim("pixels the center moved down", center.y, in: -0.1...0.1),
                    Claim("reactivity at the center", reactive[resolution.width / 2, resolution.height / 2].x, in: 0.249...0.251),
                    Claim("reactivity over the picture", reactive.mean().x, in: 0.249...0.9)
                ]
            }
        }
    }
}
