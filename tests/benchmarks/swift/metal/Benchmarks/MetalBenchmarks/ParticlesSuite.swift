internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SimulationLayout
internal import SwiftUI
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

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

private enum PiecePairing: String, CaseIterable, Sendable {
    case place
    case covered
    case sorted
    case points

    func pieces(from source: any MTLTexture, to target: any MTLTexture, in frame: EffectFrame) async throws(RenderingError) -> PictureParticles {
        let covered = PictureParticles(pairing: .covered(by: .light), turbulence: .share(1.0 / 1_280))
        return switch self {
        case .place: covered.with { pieces in pieces.pairing = .place }
        case .covered: covered
        case .sorted:
            try await covered.sorting(source, to: target, over: SIMD2(target.width, target.height), in: frame, on: FrameRing(device: source.device, label: "MetalBench.PiecePairing"))
        case .points:
            covered.with { pieces in
                pieces.pairing = .points(
                    (0..<128).flatMap { row in
                        (0..<128).map { column in
                            let (across, down) = (Double(column) / 128, Double(row) / 128)
                            return PictureParticles.Pair(from: UnitPoint(x: across, y: down), to: UnitPoint(x: 1 - down, y: across))
                        }
                    })
            }
        }
    }
}

private enum RibbonField: String, CaseIterable, Sendable {
    case swirls
    case field
    case volume

    func flow(for output: any MTLTexture) throws(RenderingError) -> Ribbons.Flow {
        switch self {
        case .swirls: .swirls(across: 1.0 / 6)
        case .field: .field(.picture(.texture(try velocity2DTexture(device: output.device, width: 256, height: 256, frame: 0))))
        case .volume:
            .volume(
                .picture(.texture(try velocity3DTexture(device: output.device, size: 32, frame: 0)), at: field_placement(basis: .site, origin: .init(x: -2, y: -2, z: -6), turn: .init()), extent: SIMD3(4, 4, 5)),
                corner: SIMD3(-2, -2, -6), size: SIMD3(4, 4, 5), seen: try defaultViewportCamera(width: output.width, height: output.height))
        }
    }
}

private let ribbons = RibbonField.allCases.flatMap { field in
    [256, 2_048].map { count in
        EffectCase(
            ["flow": field.rawValue, "ribbons": "\(count)"], at: .running, answer: changes(light: 1.00001...3, detail: 0.9...2, touched: 5e-4...0.98, balance: nil)
        ) { surfaces throws(RenderingError) in
            Ribbons(
                along: try field.flow(for: surfaces.output), count: count, width: .length(5), root: .stated(Color(red: 0.2, green: 0.7, blue: 1)),
                tip: .stated(Color(red: 1, green: 0.4, blue: 0.8, opacity: 0.1)),
                seed: 3)
        }
    }
}

private let trails = [4_096, 32_768].map { count in
    let trod = TrailAgents(count: count, food: .picture(.content).combined(.product, with: .value(1), lanes: (.luminance, .each)), color: .stated(Color(red: 0.95, green: 0.85, blue: 0.3)), seed: 17)
    return EffectCase(trod, ["agents": "\(count)"], at: .running, answer: changes(light: 0.5...3, detail: 0.5...2, touched: 5e-4...0.98, balance: nil))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerParticles() {
    registerEffects(populations + celebrations + drifting + ribbons + trails)
    registerPictures()
}

private func registerPictures() {
    PiecePairing.allCases.forEach { pairing in
        registerMetalWorkload("PictureParticles.encode", tags: ["pairing": pairing.rawValue]) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let frame = EffectFrame(covering: surfaces.output)
            let pieces = try await pairing.pieces(from: surfaces.natural[0], to: surfaces.natural[1], in: frame)
            return Workload(into: surfaces.output) { step, graph throws(RenderingError) in
                try pieces.encode(
                    from: surfaces.natural[0], progress: step.isMultiple(of: 2) ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.natural[1], in: frame)
            } answer: { step, picture in
                let isLater = !step.isMultiple(of: 2)
                return [Claim("coverage", picture.mean().w, in: 0.05...1), Claim("red over blue in the pieces", picture.warmth / picture.mean().w, in: isLater ? 0.001...0.3 : (-0.3)...(-0.001))]
            }
        }
    }
}
