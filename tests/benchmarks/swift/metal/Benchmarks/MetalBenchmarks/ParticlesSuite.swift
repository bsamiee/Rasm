internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let morphSpacing: Float = 1.0 / 128

private let spatialGrids: [(points: Int, cellSize: Float)] = [(4_096, 16), (32_768, 8)]
private let particleCounts: [(particles: UInt32, flocking: Bool)] = [(512, false), (2_048, false), (512, true)]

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

private func bucketed(_ points: [SIMD2<Float>], cellSize: Float, across cells: Int) -> [[UInt32]] {
    let groups = Dictionary(grouping: points.indices) { index in
        let cell = simd_clamp(points[index] / cellSize, .zero, SIMD2(repeating: Float(cells - 1)))
        return Int(cell.x) + cells * Int(cell.y)
    }
    return (0..<(cells * cells)).map { cell in (groups[cell] ?? []).map { index in UInt32(index) } }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerParticles() {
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
                return Workload(into: output) { step, graph throws(RenderingError) in
                    try ParticleLayers.curlRibbons(
                        destination: output, session: session, count: count, halfWidth: .pixels(2.5), root: SIMD4(0.2, 0.7, 1, 0.9), tip: SIMD4(1, 0.4, 0.8, 0.1), flow: flow,
                        in: EffectFrame(covering: output, context: EffectContext(time: Double(step) / 60)), into: &graph, seed: 3)
                } answer: { _, picture in
                    [picture.drawn(on: 5e-4...0.98)]
                }
            }
        }
    }
}

private func registerPopulations() {
    spatialGrids.forEach { row in
        registerMetalWorkload("SpatialCellIndex.encode", tags: ["points": "\(row.points)", "cellSize": "\(Int(row.cellSize))"], at: Resolution(width: 512, height: 512)) {
            resolution async throws(RenderingError) in
            let device = try Renderer.shared.device
            let cells = resolution.width / Int(row.cellSize)
            let points = (0x5100...0x5101).map { salt in
                var random = DeterministicLCG(seed: workloadSeed ^ UInt32(salt))
                return (0..<row.points).map { _ in SIMD2(random.nextUnit(), random.nextUnit()) * Float(resolution.width) }
            }
            let buffers = try points.map { points throws(RenderingError) in try makeBuffer(points, device: device) }
            let session = ComputeEffectSession(device: device)
            return Workload { step, _, graph throws(RenderingError) in
                try SpatialCellIndex.encode(points: buffers[cycling: step], count: row.points, cellSize: row.cellSize, size: SIMD2(repeating: UInt32(cells)), into: &graph, session: session)
            } answer: { step, index, read in
                let expected = bucketed(points[cycling: step], cellSize: row.cellSize, across: cells)
                let offsets = try await read.values(UInt32.self, count: expected.count + 1, from: index.offsets).map { offset in Int(offset) }
                let ordered = try await read.values(UInt32.self, count: row.points, from: index.indices)
                let right = expected.indices.count { cell in
                    let range = offsets[cell]..<max(offsets[cell], offsets[cell + 1])
                    return range.upperBound <= ordered.count && ordered[range].sorted() == expected[cell]
                }
                return [Claim("share of cells listing exactly the points inside them", Float(right) / Float(expected.count), in: 1...1)]
            }
        }
    }

    [96, 1_024].forEach { count in
        registerMetalWorkload("CelebrationBurst.encode", tags: ["particles": "\(count)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let burst = CelebrationBurst(startTime: 0, count: count)
            return Workload(into: output) { step, graph throws(RenderingError) in
                try burst.encode(at: step.isMultiple(of: 2) ? 0.35 : 0.7, destination: output, context: .idle, budget: .full, into: &graph)
            } answer: { _, picture in
                [picture.drawn(on: 1e-4...0.5)]
            }
        }
    }

    particleCounts.forEach { row in
        registerMetalWorkload("ParticleSystem.encode", tags: ["particles": "\(row.particles)", "flocking": row.flocking ? "on" : "off"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let session = ComputeEffectSession(device: output.device)
            let pixel: Float = 1 / Float(resolution.height)
            let flock = ParticleSystem.Flocking(radius: 48 * pixel, separation: 1.2 * pixel * pixel, alignment: 0.7, cohesion: 0.5)
            let others = Double(row.particles - 1)
            let effect = ParticleSystem.ambient.with { system in
                system.emission = .flow(rate: others / Double(system.flight.lifetime.upperBound))
                system.flocking = row.flocking ? flock : nil
            }
            return Workload(into: output) { step, graph throws(RenderingError) in
                try effect.encode(destination: output, context: EffectContext(time: Double(step) / 60 + 0.1), budget: .full, session: session, into: &graph)
            } answer: { _, picture in
                [picture.drawn(on: 1e-5...0.98)]
            }
        }
    }

    [4_096, 32_768].forEach { agents in
        registerMetalWorkload("TrailAgents.encode", tags: ["agents": "\(agents)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let foods = try resolution.textures(on: output.device, scalarR16Texture)
            let session = ComputeEffectSession(device: output.device)
            let trails = TrailAgents(count: agents, seed: 17)
            return Workload(into: output) { step, graph throws(RenderingError) in
                try trails.encode(
                    food: foods[cycling: step], destination: output, ink: SIMD4(0.95, 0.85, 0.3, 1), session: session,
                    in: EffectFrame(covering: output, context: EffectContext(time: Double(step) / 60)), into: &graph)
            } answer: { _, picture in
                let ink = picture.mean()
                return [picture.drawn(on: 5e-4...0.98), Claim("red over blue in the ink", ink.x / ink.z, in: 3...3.35)]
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
