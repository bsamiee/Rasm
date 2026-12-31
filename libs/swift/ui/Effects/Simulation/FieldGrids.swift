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
        let texels: [SIMD4<Float>]
        let width: Int
        let height: Int

        fileprivate init(_ texture: any MTLTexture) throws(RenderingError) {
            texels = try texture.rgba32FloatTexels()
            (width, height) = (texture.width, texture.height)
        }
    }

    private struct Solved: Sendable {
        let grid: Grid
        let frame: EffectFrame
        let target: any MTLTexture
        let ring: FrameRing
        let session: ComputeEffectSession
        var turn = 0
    }

    struct Reader: Hashable, Sendable {
        let name: String
        private let fields: [Field]
        private let pictures: [FieldPicture]

        init(_ name: String, of record: AuthoredRecord) { (self.name, fields, pictures) = (name, record.reads, record.pictures) }
    }

    private struct State: Sendable {
        private static let idleTurns = 8

        private(set) var solved: [FieldReading: Solved] = [:]
        private var refused: [FieldReading: (frame: EffectFrame, error: RenderingError)] = [:]
        private var wanted: [FieldReading: EffectFrame] = [:]
        private var running: [FieldReading: EffectFrame]?
        private(set) var work: Task<Void, Never>?
        private var turn = 0
        private var lost: [Reader: RenderingError] = [:]
        private var pending = Set<Reader>()

        mutating func asking(for reading: FieldReading, in frame: EffectFrame, on grids: FieldGrids) -> Result<Grid, RenderingError> {
            let refusal = refused[reading].flatMap { refused in refused.frame == frame ? refused.error : nil }
            let isAnswered = refusal != nil || solved[reading]?.frame == frame || running?[reading] == frame
            wanted[reading] = isAnswered ? nil : frame
            solved[reading]?.turn = turn
            work = work == nil && !wanted.isEmpty ? Task<Void, Never> { [weak grids] in await grids?.solve() } : work
            let held = solved[reading].flatMap { solved in solved.frame.at(frame.context.time) == frame ? Result<Grid, RenderingError>.success(solved.grid) : nil }
            return refusal.map(Result.failure) ?? held ?? .failure(.unmet(.measuredField(reading.name)))
        }

        mutating func next() -> [FieldReading: EffectFrame]? {
            turn += 1
            solved = solved.filter { _, held in turn - held.turn < Self.idleTurns }
            running = wanted.isEmpty ? nil : exchange(&wanted, with: [:])
            work = running == nil ? nil : work
            return running
        }

        func refusal(of reader: Reader) -> RenderingError? { lost[reader] }

        mutating func lookups(for reader: Reader, after waits: SubmissionWaits) -> SubmissionWaits? {
            lost[reader] == nil && !waits.isEmpty && pending.insert(reader).inserted ? waits : nil
        }

        mutating func settle(_ reader: Reader, by error: RenderingError?) {
            pending.remove(reader)
            lost[reader] = error == .cancelled ? nil : error
        }

        mutating func take(_ answer: Result<Solved, RenderingError>, of reading: FieldReading, in frame: EffectFrame) {
            switch answer {
            case .success(var fresh):
                fresh.turn = turn
                (solved[reading], refused[reading]) = (fresh, nil)
            case .failure(let error): refused[reading] = error == .cancelled ? nil : (frame, error)
            }
        }
    }

    private var revision = 0
    @ObservationIgnored private nonisolated let state = Mutex(State())
    nonisolated let renderer: Renderer?

    nonisolated init(renderer: Renderer? = nil) { self.renderer = renderer }

    var observed: FieldGrids {
        _ = revision
        return self
    }

    nonisolated static func == (left: FieldGrids, right: FieldGrids) -> Bool { left === right }

    // --- [ASKING]

    nonisolated func grid(of reading: FieldReading, in frame: EffectFrame, within most: Int) throws(RenderingError) -> Grid {
        let sides = try reading.sides(in: frame, within: most)
        try RenderingError.require(sides.x <= most / sides.y, .capacity(sides.x * sides.y, limit: most))
        var asked = frame
        (asked.context, asked.grids, asked.survey) = (frame.context.read(by: reading.drivers), nil, nil)
        return try state.withLock { state in state.asking(for: reading, in: asked, on: self) }.get()
    }

    nonisolated func pass(awaiting reader: Reader, after waits: SubmissionWaits) -> InlinePass {
        refresh(reader, after: waits)
        return state.withLock { state in state.refusal(of: reader) }.map(InlinePass.unsupported) ?? .awaitingField(reader.name)
    }

    nonisolated func refresh(_ reader: Reader, after waits: SubmissionWaits) {
        let pending = state.withLock { state in state.lookups(for: reader, after: waits) }
        pending.map { waits in
            _ = Task { @MainActor [weak self] in
                let error = await RenderingError.failure { () async throws(RenderingError) in try await waits.arrive() }
                self?.state.withLock { state in state.settle(reader, by: error) }
                switch error {
                case .cancelled?: break
                case .some, nil: self?.refresh()
                }
            }
        }
    }

    // --- [SOLVING]

    nonisolated func settle() async { await state.withLock(\.work)?.value }

    private nonisolated func solve() async {
        while let batch = state.withLock({ state in state.next() }) {
            let ring = Result { () throws(RenderingError) in try renderer.orShared().offscreenRing() }
            await batch.concurrentForEach { reading, frame in
                let answer = await Result { () async throws(RenderingError) in try await self.solve(reading, in: frame, on: ring.get()) }
                self.state.withLock { state in state.take(answer, of: reading, in: frame) }
            }
            await refresh()
        }
    }

    private nonisolated func solve(_ reading: FieldReading, in frame: EffectFrame, on ring: FrameRing) async throws(RenderingError) -> Solved {
        let held = state.withLock { state in state.solved[reading].flatMap { held in held.ring === ring ? held : nil } }
        let session = held?.session ?? ComputeEffectSession(ring: ring)
        let target = try reading.target(in: frame, reusing: held?.target, on: ring.device)
        let ticket = try await ring.submit(label: "Effects.FieldGrids") { graph throws(RenderingError) in
            let textures = EffectTextures(destination: target, session: session)
            let field = try reading.field(of: textures, in: frame, into: &graph)
            try graph.write([FieldTarget(field, into: target)], over: FieldBox(frame.bounds.size.extent), of: textures, in: frame)
        }
        _ = try await ticket.completion()
        return Solved(grid: try Grid(target), frame: frame, target: target, ring: ring, session: session)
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
