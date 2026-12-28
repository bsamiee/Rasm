internal import Concurrency
internal import CoreGraphics
internal import Foundation
internal import Interface
@unsafe @preconcurrency internal import Metal
internal import Observation
internal import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable internal final class FieldGrids: Equatable {
    struct Grid: Sendable {
        static let blank = Self(texels: Data(count: MemoryLayout<SIMD4<Float>>.stride), width: 1, height: 1)

        let texels: Data
        let width: Int
        let height: Int
    }

    private struct Moment: Equatable, Sendable {
        let time: Double
        let size: CGSize
        let interaction: SurfaceInteraction

        init(_ frame: EffectFrame, of reading: FieldReading) {
            (time, size) = (frame.context.time, frame.bounds.size)
            interaction = reading.drivers.isDisjoint(with: [.hover, .drag]) ? .idle : frame.context.interaction
        }
    }

    private struct Solved: Sendable {
        let grid: Grid
        let moment: Moment
        let target: any MTLTexture
        var turn = 0

        func used(at turn: Int) -> Self {
            var copy = self
            copy.turn = turn
            return copy
        }
    }

    private struct State: Sendable {
        private static let idleTurns = 8

        private(set) var solved: [FieldReading: Solved] = [:]
        private var wanted: [FieldReading: EffectFrame] = [:]
        private var refused: (error: RenderingError, moments: [FieldReading: Moment])?
        private var work: (ring: FrameRing, session: ComputeEffectSession)?
        private var turn = 0
        private var isRunning = false

        mutating func asking(for reading: FieldReading, in frame: EffectFrame) -> (grid: Grid, failure: RenderingError?, starts: Bool) {
            let alike: [Solved] = solved.compactMap { other, held in reading.isAlike(other) ? held : nil }
            let shown = solved[reading] ?? alike.max { left, right in left.turn < right.turn }
            let answered: [Moment?] = [solved[reading]?.moment, refused?.moments[reading]]
            let isAnswered = answered.contains(Moment(frame, of: reading))
            wanted[reading] = isAnswered ? nil : frame
            solved[reading]?.turn = turn
            let starts = !isRunning && !wanted.isEmpty
            isRunning = isRunning || starts
            return (shown?.grid ?? .blank, refused?.error, starts)
        }

        mutating func next() -> [FieldReading: EffectFrame]? {
            turn += 1
            isRunning = !wanted.isEmpty
            return wanted.isEmpty ? nil : exchange(&wanted, with: [:])
        }

        mutating func session(on ring: FrameRing) -> ComputeEffectSession {
            let held = work.flatMap { work in work.ring === ring ? work.session : nil } ?? ComputeEffectSession(ring: ring)
            work = (ring, held)
            return held
        }

        mutating func take(_ answer: Result<[FieldReading: Solved], RenderingError>, of batch: [FieldReading: EffectFrame]) {
            switch answer {
            case .success(let fresh):
                refused = nil
                solved = solved.filter { _, held in turn - held.turn < Self.idleTurns }.merging(fresh.mapValues { held in held.used(at: turn) }) { _, fresh in fresh }
            case .failure(let error): refused = (error, batch.mapKeyedValues { reading, frame in Moment(frame, of: reading) })
            }
        }
    }

    private var revision = 0
    @ObservationIgnored private nonisolated let state = Mutex(State())

    var observed: FieldGrids {
        _ = revision
        return self
    }

    nonisolated static func == (left: FieldGrids, right: FieldGrids) -> Bool { left === right }

    // --- [ASKING]

    nonisolated func grid(of reading: FieldReading, in frame: EffectFrame) throws(RenderingError) -> Grid {
        let whole = EffectFrame(size: frame.bounds.size, context: frame.context, budget: frame.budget)
        let (grid, failure, starts) = state.withLock { state in state.asking(for: reading, in: whole) }
        switch starts {
        case true: Task { await run() }
        case false: ()
        }
        switch failure {
        case let failure?: throw failure
        case nil: return grid
        }
    }

    nonisolated func refresh(after waits: SubmissionWaits) {
        switch waits.isEmpty {
        case true: ()
        case false:
            Task {
                _ = await Result { () async throws(RenderingError) in try await waits.arrive() }
                await refresh()
            }
        }
    }

    // --- [SOLVING]

    private func refresh() { revision += 1 }

    private nonisolated func run() async {
        while let batch = state.withLock({ state in state.next() }) {
            let answer = await Result { () async throws(RenderingError) in try await solve(batch) }
            state.withLock { state in state.take(answer, of: batch) }
        }
        await refresh()
    }

    private nonisolated func solve(_ batch: [FieldReading: EffectFrame]) async throws(RenderingError) -> [FieldReading: Solved] {
        let renderer =
            switch MTLCreateSystemDefaultDevice() {
            case let device?: try Renderer.shared(for: device)
            case nil: throw .metal4Unsupported
            }
        let ring = renderer.offscreen
        let (session, held) = state.withLock { state in (state.session(on: ring), state.solved) }
        let targets = try batch.map { reading, frame throws(RenderingError) in (reading: reading, frame: frame, target: try reading.target(in: frame, reusing: held[reading]?.target, on: ring.device))
        }
        let ticket = try await ring.submit(label: "Effects.FieldGrids") { graph throws(RenderingError) in
            _ = try targets.map { reading, frame, target throws(RenderingError) in
                let textures = EffectTextures(destination: target, session: session)
                let field = try reading.field(of: textures, in: frame, into: &graph)
                try graph.write([FieldTarget(field, into: target)], over: FieldBox(frame.bounds.size.extent), of: textures, in: frame)
            }
        }
        _ = try await ticket.completion()
        return Dictionary(uniqueKeysWithValues: targets.map { reading, frame, target in (reading, Solved(grid: Grid(target), moment: Moment(frame, of: reading), target: target)) })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FieldGrids.Grid {
    fileprivate init(_ texture: any MTLTexture) {
        let row = texture.width * MemoryLayout<SIMD4<Float>>.stride
        var texels = Data(count: row * texture.height)
        unsafe texels.withUnsafeMutableBytes { bytes in
            unsafe bytes.baseAddress.map { first in unsafe texture.getBytes(first, bytesPerRow: row, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0) }
        }
        self.init(texels: texels, width: texture.width, height: texture.height)
    }
}

extension FieldReading {
    fileprivate func target(in frame: EffectFrame, reusing held: (any MTLTexture)?, on device: any MTLDevice) throws(RenderingError) -> any MTLTexture {
        let size = frame.bounds.size.extent
        let sides = SIMD2<Int>(pointwiseMax(size / max(size.max(), .leastNormalMagnitude) * Float(max(cells, 1)), .one), rounding: .toNearestOrAwayFromZero)
        switch held {
        case let held? where (held.width, held.height) == (sides.x, sides.y): return held
        case .some, nil:
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: sides.x, height: sides.y, mipmapped: false)
            (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite], .shared)
            return try device.texture(descriptor, label: "Effects.FieldGrid")
        }
    }
}
