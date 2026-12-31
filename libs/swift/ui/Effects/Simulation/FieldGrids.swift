internal import Concurrency
internal import Encoding
internal import Foundation
internal import Interface
@unsafe @preconcurrency internal import Metal
internal import Observation
internal import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class FieldGrids: Equatable {
    struct Grid: Sendable {
        let texels: Data
        let width: Int
        let height: Int

        fileprivate init(_ texture: any MTLTexture) throws(RenderingError) {
            texels = try RecordRows(texture.rgba32FloatTexels()).bytes
            (width, height) = (texture.width, texture.height)
        }
    }

    private struct Solved: Sendable {
        let grid: Grid
        let frame: EffectFrame
        let target: any MTLTexture
        var turn = 0
    }

    struct Reader: Equatable, Sendable {
        let name: String
        private let fields: [Field]
        private let pictures: [FieldPicture]

        init(_ name: String, of record: AuthoredRecord) { (self.name, fields, pictures) = (name, record.reads, record.pictures) }
    }

    private enum Work: Sendable {
        case readings
        case lookups(SubmissionWaits, for: Reader)

        func start(on grids: FieldGrids) { Task { [weak grids] in await grids?.perform(self) } }
    }

    private struct State: Sendable {
        private static let idleTurns = 8

        private(set) var solved: [FieldReading: Solved] = [:]
        private var refused: [FieldReading: (frame: EffectFrame, error: RenderingError)] = [:]
        private var wanted: [FieldReading: EffectFrame] = [:]
        private var running: [FieldReading: EffectFrame]?
        private var work: (ring: FrameRing, session: ComputeEffectSession)?
        private var turn = 0
        private var lost: [String: (reader: Reader, error: RenderingError)] = [:]

        mutating func asking(for reading: FieldReading, in frame: EffectFrame) -> (answer: Result<Grid, RenderingError>, work: Work?) {
            let refusal = refused[reading].flatMap { refused in refused.frame == frame ? refused.error : nil }
            let isAnswered = refusal != nil || solved[reading]?.frame == frame || running?[reading] == frame
            wanted[reading] = isAnswered ? nil : frame
            solved[reading]?.turn = turn
            let work = running == nil && !wanted.isEmpty ? Work.readings : nil
            running = work == nil ? running : [:]
            let held = solved[reading].map { solved in Result<Grid, RenderingError>.success(solved.grid) }
            return (refusal.map(Result.failure) ?? held ?? .failure(.unmet(.measuredField(reading.name))), work)
        }

        mutating func next() -> [FieldReading: EffectFrame]? {
            turn += 1
            solved = solved.filter { _, held in turn - held.turn < Self.idleTurns }
            running = wanted.isEmpty ? nil : exchange(&wanted, with: [:])
            return running
        }

        func refusal(of reader: Reader) -> RenderingError? { lost[reader.name].flatMap { held in held.reader == reader ? held.error : nil } }

        func lookups(for reader: Reader, after waits: SubmissionWaits) -> Work? { refusal(of: reader) == nil && !waits.isEmpty ? .lookups(waits, for: reader) : nil }

        mutating func settle(_ reader: Reader, by error: RenderingError?) { lost[reader.name] = error.flatMap { error in error == .cancelled ? nil : (reader, error) } }

        mutating func session(on ring: FrameRing) -> ComputeEffectSession {
            let held = work.flatMap { work in work.ring === ring ? work.session : nil } ?? ComputeEffectSession(ring: ring)
            work = (ring, held)
            return held
        }

        mutating func take(_ answer: Result<Solved, RenderingError>, of reading: FieldReading, in frame: EffectFrame) {
            switch answer {
            case .success(let fresh): (solved[reading], refused[reading]) = (Solved(grid: fresh.grid, frame: frame, target: fresh.target, turn: turn), nil)
            case .failure(let error): refused[reading] = error == .cancelled ? nil : (frame, error)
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

    nonisolated func grid(of reading: FieldReading, in frame: EffectFrame, within most: Int) throws(RenderingError) -> Grid {
        let sides = try reading.sides(in: frame, within: most)
        try RenderingError.require(sides.x <= most / sides.y, .capacity(sides.x * sides.y, limit: most))
        let asked = EffectFrame(size: frame.bounds.size, context: frame.context.read(by: reading.drivers), budget: frame.budget)
        let (answer, work) = state.withLock { state in state.asking(for: reading, in: asked) }
        work?.start(on: self)
        return try answer.get()
    }

    nonisolated func pass(awaiting reader: Reader, after waits: SubmissionWaits) -> InlinePass {
        refresh(reader, after: waits)
        return state.withLock { state in state.refusal(of: reader) }.map(InlinePass.unsupported) ?? .awaitingField(reader.name)
    }

    nonisolated func refresh(_ reader: Reader, after waits: SubmissionWaits) { state.withLock { state in state.lookups(for: reader, after: waits) }?.start(on: self) }

    // --- [SOLVING]

    nonisolated func settle() async {
        while let batch = state.withLock({ state in state.next() }) {
            await batch.concurrentForEach { reading, frame in
                let answer = await Result { () async throws(RenderingError) in try await self.solve(reading, in: frame) }
                self.state.withLock { state in state.take(answer, of: reading, in: frame) }
            }
            await refresh()
        }
    }

    private nonisolated func perform(_ work: Work) async {
        switch work {
        case .readings: await settle()
        case .lookups(let waits, let reader):
            let error = await RenderingError.failure { () async throws(RenderingError) in try await waits.arrive() }
            state.withLock { state in state.settle(reader, by: error) }
            await refresh()
        }
    }

    private nonisolated func solve(_ reading: FieldReading, in frame: EffectFrame) async throws(RenderingError) -> Solved {
        let ring = try Renderer.shared.offscreenRing()
        let (session, held) = state.withLock { state in (state.session(on: ring), state.solved[reading]?.target) }
        let target = try reading.target(in: frame, reusing: held, on: ring.device)
        let ticket = try await ring.submit(label: "Effects.FieldGrids") { graph throws(RenderingError) in
            let textures = EffectTextures(destination: target, session: session)
            let field = try reading.field(of: textures, in: frame, into: &graph)
            try graph.write([FieldTarget(field, into: target)], over: FieldBox(frame.bounds.size.extent), of: textures, in: frame)
        }
        _ = try await ticket.completion()
        return Solved(grid: try Grid(target), frame: frame, target: target)
    }

    private func refresh() { revision += 1 }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FieldReading {
    fileprivate func sides(in frame: EffectFrame, within most: Int) throws(RenderingError) -> SIMD2<Int> {
        try RenderingError.require(frame.isMeasured, .parameters)
        try RenderingError.require(count: cells, within: 1...most, at: "cells")
        let size = frame.bounds.size.extent
        return SIMD2<Int>(pointwiseMax(size / size.max() * Float(cells), .one), rounding: .toNearestOrAwayFromZero)
    }

    fileprivate func target(in frame: EffectFrame, reusing held: (any MTLTexture)?, on device: any MTLDevice) throws(RenderingError) -> any MTLTexture {
        let sides = try sides(in: frame, within: device.maximumTexture2DExtent)
        let descriptor = MTLTextureDescriptor.plane(.rgba32Float, over: sides)
        descriptor.storageMode = .shared
        let kept = held.flatMap { held in held.device === device && held.extent == sides ? held : nil }
        return switch kept {
        case let kept?: kept
        case nil: try device.texture(descriptor, label: "Effects.FieldGrid")
        }
    }
}
