internal import BenchmarkSupport
internal import Containers
internal import CoreGraphics
internal import Darwin
internal import Effects
internal import EffectsLayout
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
internal import Rendering
internal import ShadingLayout
internal import SimulationLayout
internal import SwiftUI
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let rained = 1_000.0

private func sky(_ clouds: Clouds? = nil) -> Sky {
    var sun = effect_sky_body.sun
    sun.direction = packed_float3(x: 0.4057, y: 0.5071, z: 0.7606)
    return Sky(bodies: [Sky.Body(sun)], clouds: clouds)
}

private func drifting(_ count: Int, lifetime: Float = 3) -> ParticleSystem {
    ParticleSystem.ambient.with { system in system.sources = [.stream(.ellipse, rate: Float(count) / lifetime, of: .init(life: lifetime...lifetime, radius: 0.0012...0.0034, speed: 0...0.02))] }
}

private func ribbons(_ flow: Ribbons.Flow) -> Ribbons {
    Ribbons(along: flow, count: 2_048, width: .length(5), root: .stated(Color(red: 0.2, green: 0.7, blue: 1)), tip: .stated(Color(red: 1, green: 0.4, blue: 0.8, opacity: 0.1)), seed: 3)
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

extension Workload {
    @ListBuilder<Workload> static var air: [Self] {
        Self(sky(), "clear").shows(light: 1e-4...100, detail: 1e-6...100)
        let clouds: KeyValuePairs<String, (steps: UInt32, halfLife: Float)> = ["clouds-48-steps": (48, 0), "clouds-over-frames": (32, 0.05)]
        clouds.map { name, settings in
            var drawing = unsafe effect_cloud_drawing.live
            unsafe (drawing.samples, drawing.half_life) = (settings.steps, settings.halfLife)
            let deck = unsafe Clouds([Clouds.Deck(.humilis)], drawn: drawing)
            return Self(sky(deck), name).shows(light: 1e-4...40, detail: 1e-5...20)
        }
        Self(Starfield(), "stars").shows(light: 0.2...1.5, detail: 0.2...1.5, changed: 0.0005...1)
        Self(Starfield(nebula: .init(stops: -1), dust: .init(depth: 1.5)), "nebula").shows(light: 0.3...8, detail: 0.2...6, changed: 0.3...1)
        Self(Lightning().withoutFlashes, "branched").shows(light: 1.0001...1.6, detail: 0.9...1.4, changed: 0.0005...0.7)
    }

    @ListBuilder<Workload> static var water: [Self] {
        Self("rain", from: rained) { _ in Precipitation(.rain, of: try Storm(.shower)) }.shows(light: 0.7...2, detail: 0.3...1.5, changed: 0.001...1)
        Self("rain-on-a-pane") { _ in PaneDrops(in: try Storm(.shower)) }.shows(light: 0.7...1.3, changed: 0.02...1)
        Self(Caustics(), "4-waves").shows(light: 0.7...1.5, detail: 0.2...2, changed: 0.8...1)
        let sun: shading_light = {
            var sun = shading_light()
            (sun.shape, sun.angular_radius) = (.distant, 0.00465)
            (sun.center, sun.radiance) = (packed_float3(x: 0.4, y: 0.35, z: 0.85), packed_float3(x: 44_000, y: 42_000, z: 39_000))
            return sun
        }()
        Self(OceanSurface(lamps: [SceneLamp(sun)], resolution: 256), "256-waves").shows(light: 1e-4...40, detail: 1e-6...40)
        Self("4096-particles") { stage in
            let container = Field.picture(.texture(try await stage.disc { distance in SIMD4(Float16(distance), 0, 0, 1) }), extent: SIMD3(SIMD2<Float>(stage.size), 0), lanes: 0..<1)
            return LiquidParticles(count: 4_096, in: CGRect(x: 0.21, y: 0.19, width: 0.42, height: 0.37), container: container, cellSize: 8, seed: 7)
        }.shows(light: 0.5...1.1, detail: 0.5...1.2, changed: 0.0005...0.6)
    }

    @ListBuilder<Workload> static var ground: [Self] {
        let storms: KeyValuePairs<String, shading_weather_storm> = ["rained": .shower, "snowed": .snowfall]
        storms.map { name, storm in Self(name, from: rained) { _ in GroundWeather(after: try Storm(storm)) }.shows(light: 0.3...3, detail: 0.2...2, changed: 0.1...1) }
        Self(GroundCover.self, "400-plants-a-square-meter") { stage in
            let light = effect_ground_light(direction: packed_float3(x: 0.48, y: 0.8, z: 0.36), sun: packed_float3(x: 1, y: 0.96, z: 0.9), sky: packed_float3(x: 0.3, y: 0.34, z: 0.4))
            var field = effect_ground_cover.meadow
            (field.corner, field.area, field.density, field.distance) = (SIMD2(-4, -8), SIMD2(8, 8), 400, 12)
            let cover = GroundCover(
                [.meadow, .reed], over: field, in: try Storm(.shower), light: light, terrain: .texture(try await stage.waves(SIMD2(256, 256))),
                density: .texture(try await stage.waves(SIMD2(256, 256), from: 0.7)))
            let depth = try stage.device.texture(.depth32Float, stage.size.x, stage.size.y, usage: .renderTarget, storage: .private)
            let attachments = MTL4RenderPassDescriptor.color(stage.output, load: .clear)
            (attachments.depthAttachment.texture, attachments.depthAttachment.loadAction, attachments.depthAttachment.storeAction) = (depth, .clear, .store)
            let (clear, camera) = (Pass.render(descriptor: attachments, label: "Clear"), try stage.camera())
            return { step, graph throws(RenderingError) in
                try graph.encode(clear)
                try graph.encode(.plan(cover.plan(over: stage.output, depth: depth, from: camera, at: rained + Stage.time(at: step))))
            }
        }.shows(light: 1e-4...1, detail: 1e-4...3, changed: 0.9...1)
    }

    @ListBuilder<Workload> static var simulation: [Self] {
        Self(Reaction(space: SimulationSpace(cells: Stage.fullHD.y)), "\(Stage.fullHD.y)-cells").shows(moving: [.timed, .counted], light: 0.1...2, detail: 0.1...1.5, changed: 0.3...1)
        let grids: KeyValuePairs<String, (cells: Int, refinement: Int)> = ["smoke-128-cells": (128, 1), "smoke-refined-twice": (256, 2)]
        grids.map { name, grid in
            var plume = simulation_fluid_source.plain
            (plume.matter.smoke, plume.matter.temperature, plume.rates.smoke, plume.rates.temperature) = (0.02, 330, 20, 20)
            let source = SimulationRow(in: CGRect(x: 0.4, y: 0.8, width: 0.2, height: 0.1), plume)
            let smoke = Fluid(sources: [source], space: SimulationSpace(cells: grid.cells, across: .open, down: .open), refinement: grid.refinement)
            return Self(smoke, name).shows(light: 0.3...2, detail: 0.3...1.5, changed: 1e-3...0.9)
        }
        let (side, depth) = (4, 10)
        let edge = 1 / Float(side)
        let space = SimulationSpace(depth: Float(depth) * edge, cells: side * Int(simulation_block_side), across: .open, down: .open, inward: .open)
        let capacity = side * side * depth
        let halfSide = side / 2
        let regions: [SIMD3<Int>] = [.init(repeating: halfSide), .init(halfSide, halfSide, depth), .init(side, side, depth)]
        regions.map { blocks in
            let awake = blocks.x * blocks.y * blocks.z
            let share = 100 * awake / capacity
            let half = (SIMD3<Float>(blocks) - 1.5) * (edge / 2)
            var source = simulation_fluid_source.plain
            source.shape.center = packed_float3(x: half.x, y: half.y, z: half.z)
            source.shape.extent = source.shape.center
            (source.matter.smoke, source.rates.smoke) = (0.1, 20)
            let smoke = Fluid(sources: [SimulationRow(source)], gravity: .zero, space: space, refinement: 1, sleep: 1e-5)
            return Self(smoke, "smoke-awake-\(share)-percent").shows(size: SIMD2(repeating: 1_024), moving: [.timed, .counted], light: 0.3...2, detail: 0.3...1.5, changed: 1e-4...0.9)
        }
        Self(Waves.self, "1-meter-a-second") { stage in
            let bump = try await stage.picture(.r32) { place in 0.1 * exp(-60 * simd_distance_squared(place, SIMD2(repeating: 0.5))) }
            let waves = Waves(damping: 0, raised: .picture(.texture(bump), extent: SIMD3(1, 1, 0), unit: .meter, lanes: 0..<1))
            let (textures, frame) = (EffectTextures(destination: stage.output, session: ComputeEffectSession(device: stage.device)), EffectFrame(covering: stage.output))
            return { step, graph throws(RenderingError) in
                let height = try waves.field(.height, of: textures, in: frame.at(Stage.time(at: step)), into: &graph)
                try graph.encode(Pass.fields([FieldTarget(height, into: stage.output)], over: FieldBox(SIMD2(1, 1))).passes)
            }
        }.shows(size: SIMD2(repeating: 512), light: -0.1...0.1, detail: 1e-6...0.1, changed: 0.9...1)
    }

    @ListBuilder<Workload> static var particles: [Self] {
        Self(drifting(2_048), "2048").shows(light: 0.9...2, detail: 0.9...1.6, changed: 1e-5...0.98)
        Self(
            drifting(512).with { system in
                let pixel = 1 / Float(Stage.fullHD.y)
                system.forces.insert(
                    .init(simulation_particle_flock(reach: 48 * pixel, heeded: 0, separation: 1.2 * pixel * pixel, alignment: 0.7, cohesion: 0.5, core: pixel, sight: .pi, others: 0)), at: 0)
            }, "flock-of-512"
        ).shows(light: 0.9...2, detail: 0.9...1.6, changed: 1e-5...0.98)
        Self(
            ParticleSystem.celebration(at: 0).with { system in
                let birth = simulation_particle_birth(life: 1.2...1.2, radius: 0.005...0.009, speed: 0.2...0.49, within: .degrees(180))
                system.sources = [.burst(in: CGRect(x: 0.5, y: 0.7, width: 0, height: 0), .init(burst: 1_024, on: 0.6, off: 0.6), of: birth)]
            }, "bursts-of-1024"
        ).shows(light: 0.9...2, detail: 0.9...1.6, changed: 1e-4...0.5)
        Self(Population.bokeh, "lens-discs").shows(light: 0.7...3, detail: 0.3...1.5, changed: 0.02...1)
        Self(Population.dust, "motes").shows(light: 1.00001...1.3, detail: 0.9...1.5, changed: 1e-4...0.8)
        Self(ribbons(.swirls(across: 1.0 / 6)), "2048-by-swirls").shows(moving: [.timed, .counted], light: 1.00001...3, detail: 0.9...2, changed: 5e-4...0.98)
        Self("2048-by-field") { stage in ribbons(.field(.picture(.texture(try await stage.vortex())))) }.shows(light: 1.00001...3, detail: 0.9...2, changed: 5e-4...0.98)
        Self("2048-by-volume") { stage in
            let (corner, size) = (SIMD3<Float>(-2, -2, -6), SIMD3<Float>(4, 4, 5))
            let place = field_placement(basis: .site, origin: .init(x: corner.x, y: corner.y, z: corner.z), turn: .init())
            return ribbons(.volume(.picture(.texture(try await stage.shear()), at: place, extent: size), corner: corner, size: size, seen: try stage.camera()))
        }.shows(light: 1.00001...3, detail: 0.9...2, changed: 5e-4...0.98)
        Self(
            TrailAgents(count: 32_768, food: .picture(.content).combined(.product, with: .value(1), lanes: (.luminance, .each)), color: .stated(Color(red: 0.95, green: 0.85, blue: 0.3)), seed: 17),
            "32768-agents"
        ).shows(moving: [.timed, .counted], light: 0.5...3, detail: 0.5...2, changed: 5e-4...0.98)
    }
}
