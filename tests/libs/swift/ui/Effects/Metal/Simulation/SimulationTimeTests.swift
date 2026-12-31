internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Fixtures
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SimulationLayout
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Film {
    let ring: FrameRing
    let session: ComputeEffectSession
    let source: any MTLTexture

    init() throws {
        let device = try GPU.current.device
        ring = try FrameRing(device: device, depth: .double)
        session = ComputeEffectSession(ring: ring)
        source = try device.texture(.rgba16, 48, 32) { _, _ in SIMD4(0.25, 0.25, 0.25, 1) }
    }

    func play(_ effect: some ComputeEffect, at rate: Int, through time: Double) async throws -> Raster<SIMD4<Float16>> {
        try await frames(rate, to: time).dropLast().async.forEach { instant in _ = try await submit(effect, in: frame(at: instant)) }
        return try await submit(effect, in: frame(at: time)).raster(.rgba16)
    }

    func render(_ effect: some ComputeEffect, at time: Double, sending sent: () -> Void = {}) async throws -> Raster<SIMD4<Float16>> {
        try await session.render(frame(at: time)) { frame in
            sent()
            return try await submit(effect, in: frame)
        }.raster(.rgba16)
    }

    private func frame(at time: Double) -> EffectFrame { EffectFrame(covering: source, context: EffectContext(time: time)) }

    private func submit(_ effect: some ComputeEffect, in frame: EffectFrame) async throws -> any MTLTexture {
        let output = try source.device.output(.rgba16, source.width, source.height)
        _ = try await ring.submit { graph throws(RenderingError) in try graph.encode(effect, EffectTextures(source: source, destination: output, session: session), in: frame) }.completion()
        return output
    }
}

private func frames(_ rate: Int, to end: Double) -> [Double] { (0...Int((end * Double(rate)).rounded())).map { frame in Double(frame) / Double(rate) } }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct SimulationTimeTests {
    private enum Follower {}
    private enum Leader {}

    private static let pattern: Reaction = {
        var maze = simulation_reaction_parameters.maze
        (maze.spacing, maze.speed) = (0.4, 0.6)
        return Reaction(maze, spots: Scatter(spacing: 0.4, size: 0.1, density: 1, seed: 3), space: SimulationSpace(cells: 64))
    }()

    private static let sparks = ParticleSystem(
        sources: [.burst(.box, .init(burst: 200, start: 0.1, length: 0.01), of: .init(life: 1...2, radius: 0.02...0.04, speed: 0.2...0.6))], forces: .flight(gravity: SIMD2(0, 1.5), swirls: 0.5),
        looks: [.glowing(covers: true)])

    private static let plume: Fluid = {
        var vent = simulation_fluid_source.plain
        (vent.matter.smoke, vent.matter.temperature, vent.rates.smoke, vent.rates.temperature) = (0.05, 340, 20, 20)
        return Fluid(sources: [SimulationRow(in: CGRect(x: 0.35, y: 0.6, width: 0.3, height: 0.3), vent)], space: SimulationSpace(cells: 32, across: .open, down: .open))
    }()

    // --- [FRAMES]

    enum Subject: String, Codable, CaseIterable { case reaction, particles, fluid }

    @Test(arguments: [24, 60, 120], Subject.allCases) func aPreviewShowsTheFrameAnExportRenders(rate: Int, subject: Subject) async throws {
        let effect: any ComputeEffect =
            switch subject {
            case .reaction: Self.pattern
            case .particles: Self.sparks
            case .fluid: Self.plume
            }
        let shown = try await Film().play(effect, at: rate, through: 0.5)
        let rendered = try await Film().render(effect, at: 0.5)
        #expect(Set(rendered.values).count > 100)
        try shown.expect(matches: rendered, within: 0)
    }

    @Test func aRecordingKeepsItsFieldsAfterTheFrameFinishes() async throws {
        let film = try Film()
        let output = try film.source.device.output(.rgba16, film.source.width, film.source.height)
        let textures = EffectTextures(source: film.source, destination: output, session: film.session)
        let frame = EffectFrame(covering: output, context: EffectContext(time: 0.125))
        var capture: Fluid.Recording?
        let ticket = try await film.ring.submit { graph throws(RenderingError) in capture = try Self.plume.snapshot(of: textures, in: frame, into: &graph) }
        let recording = try #require(capture)
        let snapshot = try await recording.snapshot(after: ticket)
        #expect(snapshot.time == 0.125)
        #expect(snapshot.field(.velocity) != nil)
        #expect(snapshot.field(.smoke) != nil)
        let slots = try Fluid.Snapshot.textures(in: [output, nil, film.source])
        try #require(slots.count == 3)
        #expect(slots[0] === output)
        #expect(slots[1] == nil)
        #expect(slots[2] === film.source)
    }

    @Test func aTapeSoughtShowsThePictureItPlaysAndRunsOnlyWhatDecidesIt() async throws {
        let tape = PlayedVideo(display: imaging_display())
        var sent = 0
        let shown = try await Film().play(tape, at: 30, through: 4)
        let sought = try await Film().render(tape, at: 4) { sent += 1 }
        #expect(sent < 60)
        try sought.expect(matches: shown, within: 0)
    }

    @Test func solversThatDifferMayNotShareTheirNumber() async throws {
        let film = try Film()
        let error = await #expect(throws: RenderingError.self) {
            _ = try await film.ring.submit { graph throws(RenderingError) in
                _ = try film.session.solver(Leader.self, as: 0, of: .init(1), in: &graph)
                _ = try film.session.solver(Leader.self, as: 0, of: .init(2), in: &graph)
            }
        }
        #expect(error?.refusal?.reason == .repeated)
    }

    // --- [READERS]

    @Test(arguments: [true, false]) func aSolverReadsTheMomentOfItsOwnStepInEitherOrder(_ leadsFirst: Bool) async throws {
        let film = try Film()
        let read = Recorded<Double>()
        func lead(to time: Double, into graph: inout PassGraph) throws(RenderingError) -> Double {
            let run = try film.session.evolve(Leader.self, for: .init(0), clock: SimulationClock(), to: time, into: &graph, make: { _ in }, step: { _, _, _ in [] })
            return Double(run.last.index) - 1 + run.share
        }
        func follow(to time: Double, into graph: inout PassGraph) throws(RenderingError) {
            _ = try film.session.evolve(
                Follower.self, for: .init(0), clock: SimulationClock(), to: time, into: &graph, make: { _ in },
                step: { _, step, graph throws(RenderingError) in
                    let moment = try lead(to: step.time, into: &graph)
                    read.append(moment - Double(step.index))
                    return []
                })
        }
        try await frames(30, to: 0.5).async.forEach { time in
            _ = try await film.ring.submit { graph throws(RenderingError) in
                _ = try leadsFirst ? lead(to: time, into: &graph) : 0
                try follow(to: time, into: &graph)
                _ = try lead(to: time, into: &graph)
            }.completion()
        }
        expectNoDifference(read.elements, Array(repeating: 0, count: 31))
    }
}
