internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import Interface
@unsafe @preconcurrency internal import Metal
internal import Observation
internal import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class FieldGrids: Equatable {
    private struct Solved: Sendable {
        let grid: FieldPicture.Samples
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
        private(set) var solved: [FieldReading: Solved] = [:]
        private var refused: [FieldReading: (frame: EffectFrame, error: RenderingError, turn: Int)] = [:]
        private var wanted: [FieldReading: EffectFrame] = [:]
        private var running: [FieldReading: EffectFrame]?
        private var work: Task<Void, Never>?
        private var turn = 0
        var lookups: [Reader: Result<Task<Void, Never>, RenderingError>] = [:]

        var tasks: [Task<Void, Never>] { lookups.values.compactMap(\.success) + (work.map { [$0] } ?? []) }

        mutating func asking(for reading: FieldReading, in frame: EffectFrame, on grids: FieldGrids) -> Result<FieldPicture.Samples, RenderingError> {
            let refusal = refused[reading].flatMap { refused in refused.frame == frame ? refused.error : nil }
            let current = running?[reading]
            let isAnswered = refusal != nil || solved[reading]?.frame == frame
            func serves(_ prior: EffectFrame) -> Bool { prior.context.time <= frame.context.time && prior.at(frame.context.time) == frame }
            running?[reading] = current.flatMap { prior in !isAnswered && serves(prior) ? prior : nil }
            wanted[reading] = isAnswered || current == frame ? nil : frame
            solved[reading]?.turn = turn
            refused[reading]?.turn = turn
            work = work ?? (wanted.isEmpty ? nil : grids.solve())
            let held = solved[reading].flatMap { solved in serves(solved.frame) ? solved.grid : nil }
            return refusal.map(Result.failure) ?? held.map(Result.success) ?? .failure(.unmet(.measuredField(reading.name)))
        }

        mutating func next() -> [FieldReading: EffectFrame]? {
            turn += 1
            solved = solved.filter { _, held in turn - held.turn < held.frame.budget.gridRetention }
            refused = refused.filter { _, held in turn - held.turn < held.frame.budget.gridRetention }
            running = wanted.isEmpty ? nil : exchange(&wanted, with: [:])
            work = running == nil ? nil : work
            return running
        }

        mutating func take(_ answer: Result<Solved, RenderingError>, of reading: FieldReading) {
            switch (running?.removeValue(forKey: reading), answer) {
            case (nil, _): break
            case (.some, .success(var fresh)):
                fresh.turn = turn
                (solved[reading], refused[reading]) = (fresh, nil)
            case (let frame?, .failure(let error)): refused[reading] = error == .cancelled ? nil : (frame, error, turn)
            }
        }
    }

    private var revision = 0
    @ObservationIgnored private nonisolated let state = Mutex(State())
    nonisolated let renderer: Renderer?

    nonisolated init(renderer: Renderer? = nil) { self.renderer = renderer }

    deinit { state.withLock(\.tasks).forEach { $0.cancel() } }

    var observed: FieldGrids {
        _ = revision
        return self
    }

    nonisolated static func == (left: FieldGrids, right: FieldGrids) -> Bool { left === right }

    // --- [ASKING]

    nonisolated func grid(of reading: FieldReading, in frame: EffectFrame, within most: Int) throws(RenderingError) -> FieldPicture.Samples {
        try RenderingError.checkCancellation()
        let sides = try reading.sides(in: frame, within: most)
        let (count, overflow) = sides.x.multipliedReportingOverflow(by: sides.y)
        try RenderingError.require(!overflow && count <= most, .capacity(overflow ? .max : count, limit: most))
        var asked = frame
        (asked.context, asked.grids, asked.survey) = (frame.context.read(by: reading.drivers), nil, nil)
        return try state.withLock { state in state.asking(for: reading, in: asked, on: self) }.get()
    }

    nonisolated func pass(awaiting reader: Reader, after waits: SubmissionWaits) -> InlinePass { refresh(reader, after: waits).map(InlinePass.unsupported) ?? .awaitingField(reader.name) }

    @discardableResult nonisolated func refresh(_ reader: Reader, after waits: SubmissionWaits) -> RenderingError? {
        func lookup() -> Task<Void, Never> {
            Task { @MainActor [weak self] in
                let failure = await RenderingError.failure { () async throws(RenderingError) in try await waits.arrive() }
                switch failure {
                case .cancelled?: self?.state.withLock { $0.lookups[reader] = nil }
                case let error:
                    self?.state.withLock { $0.lookups[reader] = error.map(Result.failure) }
                    self?.refresh()
                }
            }
        }
        return state.withLock { state in
            state.lookups[reader] = state.lookups[reader] ?? (waits.isEmpty ? nil : .success(lookup()))
            return state.lookups[reader]?.failure
        }
    }

    // --- [SOLVING]

    nonisolated func settle() async { await state.withLock(\.tasks).concurrentForEach { task in await task.value } }

    private nonisolated func solve() -> Task<Void, Never> {
        Task { [weak self, renderer] in
            while let batch = self?.state.withLock({ state in state.next() }) {
                let ring = Result { () throws(RenderingError) in try renderer.orShared().offscreenRing() }
                await batch.concurrentForEach { entry in
                    let held = self?.state.withLock { state in state.solved[entry.key] }
                    let answer = await Result { () async throws(RenderingError) in try await Self.solve(entry.key, in: entry.value, on: ring.get(), reusing: held) }
                    self?.state.withLock { state in state.take(answer, of: entry.key) }
                }
                await self?.refresh()
            }
        }
    }

    private nonisolated static func solve(_ reading: FieldReading, in frame: EffectFrame, on ring: FrameRing, reusing prior: Solved?) async throws(RenderingError) -> Solved {
        try RenderingError.checkCancellation()
        let held = prior?.ring === ring ? prior : nil
        let session = held?.session ?? ComputeEffectSession(ring: ring)
        let target = try reading.target(in: frame, reusing: held?.target, on: ring.device)
        let ticket = try await ring.submit(label: "Effects.FieldGrids") { graph throws(RenderingError) in
            let textures = EffectTextures(destination: target, session: session)
            let field = try reading.field(of: textures, in: frame, into: &graph)
            try graph.write([FieldTarget(field, into: target)], over: FieldBox(frame.bounds.size.extent), of: textures, in: frame)
        }
        _ = try await ticket.completion()
        let grid = try FieldPicture.Samples(texels: target.rgba32FloatTexels(), width: target.width)
        return Solved(grid: grid, frame: frame, target: target, ring: ring, session: session)
    }

    private func refresh() { revision += 1 }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FieldReading {
    fileprivate func sides(in frame: EffectFrame, within most: Int) throws(RenderingError) -> SIMD2<Int> {
        let extent = frame.bounds.size.extent
        try RenderingError.require(frame.isMeasured && extent.isFinite && extent.min() > 0 && most > 0, .parameters)
        try RenderingError.require(count: cells, within: 1...most, at: "cells")
        let size = SIMD2(Double(frame.bounds.width), Double(frame.bounds.height))
        let short = max(1, (size.min() / size.max() * Double(cells)).rounded())
        let shorter = try short == Double(cells) ? cells : RenderingError.require(Int(exactly: short), or: .unmet(.parameters))
        return size.x >= size.y ? SIMD2(cells, shorter) : SIMD2(shorter, cells)
    }

    fileprivate func target(in frame: EffectFrame, reusing held: (any MTLTexture)?, on device: any MTLDevice) throws(RenderingError) -> any MTLTexture {
        let sides = try sides(in: frame, within: device.maximumTexture2DExtent)
        switch held {
        case let held? where held.device === device && held.extent == sides: return held
        case .some, nil:
            let descriptor = MTLTextureDescriptor.plane(.rgba32Float, over: sides)
            descriptor.storageMode = .shared
            return try device.texture(descriptor, label: "Effects.FieldGrid")
        }
    }
}
