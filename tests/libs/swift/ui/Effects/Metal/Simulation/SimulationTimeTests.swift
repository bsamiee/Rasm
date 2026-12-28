internal import CoreGraphics
internal import CustomDump
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SimulationLayout
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Film {
    let ring: FrameRing
    let session: ComputeEffectSession
    let source: any MTLTexture

    init(width: Int = 48, height: Int = 32, history: Int = 0) throws {
        let device = try GPU.current.device
        ring = try FrameRing(device: device, depth: .double)
        session = ComputeEffectSession(ring: ring)
        session.history = history
        source = try device.texture(.rgba16, width, height) { _, _ in SIMD4(0.25, 0.25, 0.25, 1) }
    }

    private func submit(_ effect: some ComputeEffect, in frame: EffectFrame, isRefused: Bool = false) async throws -> Raster<SIMD4<Float16>> {
        let output = try source.device.output(.rgba16, source.width, source.height)
        do throws(RenderingError) {
            _ = try await ring.submit { graph throws(RenderingError) in
                try graph.encode(effect, EffectTextures(source: source, destination: output, session: session), in: frame)
                try RenderingError.require(!isRefused, .parameters)
            }.completion()
        } catch where isRefused && error == .unmet(.parameters) {}
        return try output.raster(.rgba16)
    }

    @discardableResult func show(_ effect: some ComputeEffect, at time: Double, isRefused: Bool = false) async throws -> Raster<SIMD4<Float16>> {
        try await submit(effect, in: EffectFrame(covering: source, context: EffectContext(time: time)), isRefused: isRefused)
    }

    func play(_ effect: some ComputeEffect, through times: some Sequence<Double>) async throws {
        do throws(any Error) { for time in times { try await show(effect, at: time) } }
    }

    func render(_ effect: some ComputeEffect, at time: Double, looping seconds: Double? = nil) async throws -> Raster<SIMD4<Float16>> {
        let context = EffectContext(time: time).with { shown in shown.loop = seconds }
        return try await session.render(EffectFrame(covering: source, context: context)) { frame in try await submit(effect, in: frame) }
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
        sources: [.burst(.init(burst: 200, start: 0.1, length: 0.01), of: .init(life: 1...2, radius: 0.02...0.04, speed: 0.2...0.6))], forces: .flight(gravity: SIMD2(0, 1.5), swirls: 0.5),
        looks: [.glowing(covers: true)])

    private static let plume: Fluid = {
        var vent = simulation_fluid_source.plain
        (vent.matter.smoke, vent.matter.temperature, vent.rates.smoke, vent.rates.temperature) = (0.05, 340, 20, 20)
        return Fluid(sources: [Shaped(in: CGRect(x: 0.35, y: 0.6, width: 0.3, height: 0.3), vent)], space: SimulationSpace(cells: 32, across: .open, down: .open))
    }()

    // --- [FRAMES]

    @Test(arguments: [24, 60, 120], [Self.pattern, Self.sparks, Self.plume] as [any ComputeEffect]) func aPreviewShowsTheFrameAnExportRenders(_ rate: Int, _ effect: any ComputeEffect) async throws {
        let preview = try Film()
        try await preview.play(effect, through: frames(rate, to: 0.5))
        let shown = try await preview.show(effect, at: 0.5)
        let rendered = try await Film().render(effect, at: 0.5)
        #expect(Set(rendered.values).count > 100)
        expectNoDifference(shown.values, rendered.values)
    }

    @Test func aRefusedFrameLeavesTheStateAsItWas() async throws {
        let film = try Film()
        try await film.play(Self.pattern, through: frames(60, to: 0.3))
        try await film.show(Self.pattern, at: 0.35, isRefused: true)
        let shown = try await film.show(Self.pattern, at: 0.36)
        expectNoDifference(shown.values, try await Film().render(Self.pattern, at: 0.36).values)
    }

    // --- [SCRUBBING]

    @Test(arguments: [0, 1 << 24]) func aFrameRendersTheSameAfterTimeRanOnAndBack(_ history: Int) async throws {
        let film = try Film(history: history)
        let first = try await film.render(Self.pattern, at: 0.4)
        try await film.play(Self.pattern, through: [0.5, 3, 0.45, 0.2])
        expectNoDifference(try await film.render(Self.pattern, at: 0.4).values, first.values)
    }

    @Test func aFrameBackIsShownAtOnceFromTheHistory() async throws {
        let film = try Film(history: 1 << 24)
        try await film.play(Self.pattern, through: frames(60, to: 1))
        let shown = try await film.show(Self.pattern, at: 0.9)
        #expect(!film.session.isBehind)
        expectNoDifference(shown.values, try await Film().render(Self.pattern, at: 0.9).values)
    }

    // --- [LOOPS]

    @Test(arguments: [Self.pattern, Self.sparks] as [any ComputeEffect]) func aLoopRunsIntoItsFirstFrame(_ effect: any ComputeEffect) async throws {
        let film = try Film()
        let first = try await film.render(effect, at: 0, looping: 1.5)
        let last = try await film.render(effect, at: 1.5 - 1.0 / 240, looping: 1.5)
        #expect(Set(first.values).count > 100)
        #expect(zip(last.values, first.values).allSatisfy { last, first in (last - first).max() < 0.05 && (first - last).max() < 0.05 })
        expectNoDifference(try await film.render(effect, at: 1.5, looping: 1.5).values, first.values)
    }

    // --- [SIZES]

    @Test func aResizedViewKeepsItsPatternWhileTimeStands() async throws {
        let film = try Film()
        let levels = try [32, 48].map { width in try film.source.device.output(.rgba32, width, 32) }
        @discardableResult func grow(_ level: any MTLTexture, at time: Double) async throws -> Raster<SIMD4<Float>> {
            _ = try await film.ring.submit { graph throws(RenderingError) in
                let frame = EffectFrame(covering: level, context: EffectContext(time: time))
                let amount = try Self.pattern.field(.amount, of: EffectTextures(destination: level, session: film.session), in: frame, into: &graph)
                try graph.encode(Pass.fields([FieldTarget(amount, into: level)], over: FieldBox(SIMD2(Float(level.width), Float(level.height)))).passes)
            }.completion()
            return try level.raster(.rgba32)
        }
        do throws(any Error) { for time in frames(60, to: 0.5) { try await grow(levels[0], at: time) } }
        let narrow = try await grow(levels[0], at: 0.5)
        let wide = try await grow(levels[1], at: 0.5)
        #expect(Set(narrow.values).count > 100)
        #expect((0..<32).allSatisfy { y in (0..<32).allSatisfy { x in abs(wide[x, y].x - narrow[x, y].x) < 1e-4 } })
    }

    // --- [READERS]

    @Test func aReaderOfColorJoinsWhileTheSmokeRuns() async throws {
        func smoke(from film: Film, watching tracked: Set<Fluid.Reading>, _ reading: Fluid.Reading, at time: Double) async throws -> Raster<SIMD4<Float>> {
            let level = try film.source.device.output(.rgba32, 48, 32)
            let plume = Self.plume.with { plume in plume.tracked = tracked }
            _ = try await film.ring.submit { graph throws(RenderingError) in
                let frame = EffectFrame(covering: level, context: EffectContext(time: time))
                let field = try plume.field(reading, of: EffectTextures(destination: level, session: film.session), in: frame, into: &graph)
                try graph.encode(Pass.fields([FieldTarget(field, into: level)], over: FieldBox(SIMD2(48, 32))).passes)
            }.completion()
            return try level.raster(.rgba32)
        }
        let (alone, watched) = (try Film(), try Film())
        do throws(any Error) { for time in frames(60, to: 0.3) { _ = (try await smoke(from: alone, watching: [], .smoke, at: time), try await smoke(from: watched, watching: [], .smoke, at: time)) } }
        let expected = try await smoke(from: alone, watching: [], .smoke, at: 0.35)
        let color = try await smoke(from: watched, watching: [.color], .color, at: 0.35)
        #expect((expected.values.map(\.x).max() ?? 0) > 1e-3)
        expectNoDifference(try await smoke(from: watched, watching: [.color], .smoke, at: 0.35).values, expected.values)
        #expect(zip(color.values, expected.values).allSatisfy { color, smoke in smoke.x < 1e-3 || abs(color.x - 1) < 0.02 && abs(color.y - 1) < 0.02 && abs(color.z - 1) < 0.02 })
    }

    @Test func twoReadersOfOneSimulationTakeItsStepsOnce() async throws {
        let film = try Film()
        let taken = Mutex<[Int]>([])
        func read(at time: Double, into graph: inout PassGraph) throws(RenderingError) -> Int {
            try film.session.evolve(
                Leader.self, for: 0, clock: SimulationClock(), to: time, into: &graph, make: { _ in }, step: { _, step, _ in taken.withLock { steps in steps.append(step.index) } }
            ).last.index
        }
        let ticket = try await film.ring.submit { graph throws(RenderingError) in
            let last = [try read(at: 0.05, into: &graph), try read(at: 0.05, into: &graph)]
            try RenderingError.require(last == [3, 3], .parameters)
        }
        _ = try await ticket.completion()
        expectNoDifference(taken.withLock(\.self), [0, 1, 2, 3])
    }

    @Test(arguments: [true, false]) func aSolverReadsTheMomentOfItsOwnStepInEitherOrder(_ leadsFirst: Bool) async throws {
        let film = try Film()
        let read = Mutex<[Double]>([])
        func lead(to time: Double, into graph: inout PassGraph) throws(RenderingError) -> Double {
            let (_, last, share) = try film.session.evolve(Leader.self, for: 0, clock: SimulationClock(), to: time, into: &graph, make: { _ in }, step: { _, _, _ in })
            return Double(last.index) - 1 + share
        }
        func follow(to time: Double, into graph: inout PassGraph) throws(RenderingError) {
            _ = try film.session.evolve(
                Follower.self, for: 0, clock: SimulationClock(), to: time, into: &graph, make: { _ in },
                step: { _, step, graph throws(RenderingError) in
                    let moment = try lead(to: step.time, into: &graph)
                    read.withLock { moments in moments.append(moment - Double(step.index)) }
                })
        }
        func show(_ time: Double) async throws {
            _ = try await film.ring.submit { graph throws(RenderingError) in
                _ = try leadsFirst ? lead(to: time, into: &graph) : 0
                try follow(to: time, into: &graph)
                _ = try lead(to: time, into: &graph)
            }.completion()
        }
        do throws(any Error) { for time in frames(30, to: 0.5) { try await show(time) } }
        expectNoDifference(read.withLock(\.self), Array(repeating: 0, count: 31))
    }
}
