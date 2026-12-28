internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SimulationLayout
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let morphSpacing: Float = 1.0 / 128

private let populations = [(particles: 512, flocks: false), (particles: 2_048, flocks: false), (particles: 512, flocks: true)].map { row in
    let pixel: Float = 1 / Float(Resolution.fullHD.height)
    let flock = simulation_particle_flock(reach: 48 * pixel, separation: 1.2 * pixel * pixel, alignment: 0.7, cohesion: 0.5, core: pixel, sight: .pi, others: 0)
    let system = ParticleSystem.ambient.with { system in
        system.sources = [.stream(.ellipse, rate: Float(row.particles) / 3, of: .init(life: 3...3, radius: 0.0012...0.0034, speed: 0...0.02))]
        system.forces.insert(contentsOf: row.flocks ? [.init(flock)] : [], at: 0)
    }
    return EffectCase(
        system, ["particles": "\(row.particles)", "flocking": row.flocks ? "on" : "off"], at: .running, answer: changes(light: 0.9...2, detail: 0.9...1.6, touched: 1e-5...0.98, balance: nil))
}

private let celebrations = [96, 1_024].map { count in
    let burst = ParticleSystem.celebration(at: 0).with { system in
        let birth = simulation_particle_birth(life: 1.2...1.2, radius: 0.005...0.009, speed: 0.2...0.49, within: .degrees(180))
        system.sources = [.burst(in: CGRect(x: 0.5, y: 0.7, width: 0, height: 0), .init(burst: UInt32(count), on: 0.6, off: 0.6), of: birth)]
    }
    return EffectCase(burst, ["particles": "\(count)", "bursts": "on"], at: .running, answer: changes(light: 0.9...2, detail: 0.9...1.6, touched: 1e-4...0.5, balance: nil))
}

private let drifting = [
    EffectCase(BokehParticles(), answer: changes(light: 0.7...3, detail: 0.3...1.5, touched: 0.02...1, balance: nil)),
    EffectCase(FluidDust(), answer: changes(light: 1.00001...1.3, detail: 0.9...1.5, touched: 1e-4...0.8, balance: nil))
]

private enum MorphPairing: String, CaseIterable, Sendable {
    case aligned
    case covered
    case preparedCoverage
    case authored

    func correspondence(from source: any MTLTexture, to target: any MTLTexture, spacing: Float) async throws(RenderingError) -> ParticleLayers.ImageCorrespondence {
        switch self {
        case .aligned: .aligned
        case .covered: .covered(order: .luminance)
        case .preparedCoverage:
            .preparedCoverage(
                try await ParticleLayers.prepareCoveredImageCorrespondence(
                    from: source, sourceRevision: 1, to: target, targetRevision: 1, extent: SIMD2(target.width, target.height), spacing: spacing, order: .luminance,
                    on: FrameRing(device: source.device, label: "MetalBench.MorphPairing")), sourceRevision: 1, targetRevision: 1)
        case .authored:
            .authored(
                (0..<Int((1 / spacing).rounded())).flatMap { row in
                    (0..<Int((1 / spacing).rounded())).map { column in
                        let point = SIMD2(Float(column), Float(row)) * spacing
                        return ParticleLayers.ImagePointPair(sourceUV: point, targetUV: SIMD2(1 - point.y, point.x))
                    }
                })
        }
    }
}

private enum RibbonField: String, CaseIterable, Sendable {
    case curl
    case planar
    case volume

    func flow(for output: any MTLTexture) throws(RenderingError) -> ParticleLayers.RibbonFlow {
        switch self {
        case .curl: .curl(scale: 1 / 6)
        case .planar: .planar(normalizedVelocity: try velocity2DTexture(device: output.device, width: 256, height: 256, frame: 0))
        case .volume:
            .volume(
                normalizedVelocity: try velocity3DTexture(device: output.device, size: 32, frame: 0), minimum: SIMD3(-2, -2, -6), maximum: SIMD3(2, 2, -1),
                camera: try defaultViewportCamera(width: output.width, height: output.height))
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerParticles() {
    registerEffects(populations + celebrations + drifting)
    registerPictures()
    registerRibbons()
    registerPopulations()
}

private func registerPictures() {
    MorphPairing.allCases.forEach { pairing in
        registerMetalWorkload("ParticleLayers.imageMorph", tags: ["correspondence": pairing.rawValue]) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let correspondence = try await pairing.correspondence(from: surfaces.natural[0], to: surfaces.natural[1], spacing: morphSpacing)
            return Workload(into: surfaces.output) { step, graph throws(RenderingError) in
                try ParticleLayers.imageMorph(
                    from: surfaces.natural[0], to: surfaces.natural[1], destination: surfaces.output, spacing: morphSpacing, radius: morphSpacing / 3, progress: step.isMultiple(of: 2) ? 0.35 : 0.65,
                    turbulence: morphSpacing / 10, into: &graph, correspondence: correspondence)
            } answer: { step, picture in
                let isLater = !step.isMultiple(of: 2)
                return [Claim("coverage", picture.mean().w, in: 0.05...1), Claim("red over blue in the particles", picture.warmth / picture.mean().w, in: isLater ? 0.001...0.3 : (-0.3)...(-0.001))]
            }
        }
    }
}

private func registerRibbons() {
    RibbonField.allCases.forEach { field in
        [256, 2_048].forEach { count in
            registerMetalWorkload("ParticleLayers.curlRibbons", tags: ["flow": field.rawValue, "ribbons": "\(count)"]) { resolution async throws(RenderingError) in
                let output = try resolution.output()
                let flow = try field.flow(for: output)
                let session = ComputeEffectSession(device: output.device)
                let frame = EffectFrame(covering: output)
                return Workload(into: output) { step, graph throws(RenderingError) in
                    try ParticleLayers.curlRibbons(
                        destination: output, session: session, count: count, halfWidth: .pixels(2.5), root: SIMD4(0.2, 0.7, 1, 0.9), tip: SIMD4(1, 0.4, 0.8, 0.1), flow: flow,
                        in: frame.at(Double(step) / 60), into: &graph, seed: 3)
                } answer: { _, picture in
                    [picture.drawn(on: 5e-4...0.98)]
                }
            }
        }
    }
}

private func registerPopulations() {
    [4_096, 32_768].forEach { agents in
        registerMetalWorkload("TrailAgents.encode", tags: ["agents": "\(agents)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let foods = try resolution.textures(on: output.device, scalarR16Texture)
            let session = ComputeEffectSession(device: output.device)
            let (trails, frame) = (TrailAgents(count: agents, seed: 17), EffectFrame(covering: output))
            return Workload(into: output) { step, graph throws(RenderingError) in
                try trails.encode(food: foods[cycling: step], destination: output, ink: SIMD4(0.95, 0.85, 0.3, 1), session: session, in: frame.at(Double(step) / 60), into: &graph)
            } answer: { _, picture in
                let ink = picture.mean()
                return [picture.drawn(on: 5e-4...0.98), Claim("red over blue in the ink", ink.x / ink.z, in: 3...3.4)]
            }
        }
    }

    [4_096, 32_768].forEach { count in
        registerMetalWorkload("FlowTrails.advance", tags: ["particles": "\(count)"]) { resolution async throws(RenderingError) in
            let device = try Renderer.shared.device
            let ramp = try defaultVisualizationRamp()
            let velocities = try [UInt32(0), 1].map { frame throws(RenderingError) in try velocity2DTexture(device: device, width: 256, height: 256, frame: frame) }
            let started = try FlowTrails.start(device: device, size: SIMD2(UInt16(resolution.width), UInt16(resolution.height)), count: count, lifetime: 0.5...2.5, seed: 11)
            try await prepareOnGPU(on: device, label: "FlowTrailsSetup") { graph throws(RenderingError) in try graph.encode(started.passes, bundle: EffectLibrary.bundle) }
            return Workload { step, last, graph throws(RenderingError) -> FlowTrails in
                let (next, passes) = try (last ?? started.state).advance(
                    with: velocities[cycling: step], deltaTime: 1 / 60, speed: 120, fadeHalfLife: 0.11, colorReferenceSpeed: 180, ramp: ramp, radius: 1.5)
                try graph.encode(passes)
                return next
            } answer: { _, trails, read in
                [try await read(trails.texture).drawn(on: 1e-3...0.98)]
            }
        }
    }
}
