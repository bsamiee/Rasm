internal import Algorithms
internal import Concurrency
internal import Containers
internal import DequeModule
internal import Encoding
public import Foundation
@unsafe @preconcurrency public import Metal
public import QuartzCore
public import SchedulingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class Renderer: Sendable {
    public enum FrameAttempt: Sendable {
        case submitted(GPUSubmission)
        case skipped
        case mustWait
    }

    private struct Loaded: Sendable {
        let library: PipelineLibrary
        let archives: PipelineArchives?
    }

    private struct Program: Sendable {
        let lease: TransientLease?
        var pending: Deque<PreparedPass>
        var changes: PlanChanges

        mutating func encode(_ command: [PreparedPass], into graph: inout PassGraph, label: String?, isMeasured: Bool) throws(RenderingError) {
            graph.plans = changes
            lease.map { lease in graph.retain(object: lease) }
            let measurements = isMeasured && !command.isEmpty ? graph.measurePasses(labels: command.map(\.label)) : nil
            try PreparedPass.encode(command, into: &graph, label: label, measuring: measurements?.heap)
            changes = graph.plans
        }
    }

    private static let renderers = Mutex(BoundedCache<ObjectIdentifier, Renderer>())
    package static let defaultDevice = MTLCreateSystemDefaultDevice()
    @TaskLocal static var active: Renderer?

    public let device: any MTLDevice
    let fieldDistributions = FieldDistributions()
    let fieldUploads = FieldUploads()

    private let configuration: FrameRing.Configuration
    private let access: GPUAccess
    private let ring: Mutex<FrameRing>
    private let pacer = CommandPacer()
    private let libraries = Mutex<[ShaderBundle: Deferred<Loaded, RenderingError>]>([:])
    private let pipelineArchive: URL?

    public convenience init(device: any MTLDevice, configuration: FrameRing.Configuration = .standard, pipelineArchive: URL? = nil) throws(RenderingError) {
        try self.init(device: device, configuration: configuration, pipelineArchive: pipelineArchive, access: .process)
    }

    init(device: any MTLDevice, configuration: FrameRing.Configuration, pipelineArchive: URL? = nil, access: GPUAccess) throws(RenderingError) {
        (self.device, self.configuration, self.pipelineArchive, self.access) = (device, configuration, pipelineArchive, access)
        ring = Mutex(try FrameRing(device: device, configuration: configuration, access: access))
    }

    public var offscreen: FrameRing { ring.withLock(\.self) }

    public static var shared: Renderer { get throws(RenderingError) { try shared(for: RenderingError.require(defaultDevice, or: .unavailable(.device))) } }

    public static func shared(for device: any MTLDevice) throws(RenderingError) -> Renderer {
        try renderers.withLock { renderers throws(RenderingError) in
            try renderers.value(forKey: ObjectIdentifier(device)) { () throws(RenderingError) in try Renderer(device: device, pipelineArchive: PipelineArchives.sharedDirectory) }
        }
    }

    static func current(for device: (any MTLDevice)?) throws(RenderingError) -> Renderer { try active.orShared(for: device) }

    static func releaseUploads(on device: any MTLDevice) { renderers.withLock { renderers in renderers.peek(ObjectIdentifier(device)) }?.fieldUploads.removeAll() }

    package func offscreenRing() throws(RenderingError) -> FrameRing {
        try ring.withLock { held throws(RenderingError) in
            held = try held.needsReplacement ? FrameRing(device: device, configuration: configuration, access: access) : held
            return held
        }
    }

    // --- [LIBRARIES]

    public func pipelineLibrary(bundle: ShaderBundle? = nil) throws(RenderingError) -> PipelineLibrary { try open(bundle ?? .rendering).library }

    package func pipelineLibrary(for request: ComputeRequest, in source: Pass.Library) throws(RenderingError) -> PipelineLibrary { try owner(of: request.requiredFunctions, in: source) }
    package func pipelineLibrary(for request: RenderRequest, in source: Pass.Library) throws(RenderingError) -> PipelineLibrary { try owner(of: request.requiredFunctions, in: source) }

    func prepared(_ request: ComputeRequest, in source: Pass.Library) throws(RenderingError) -> (any MTLComputePipelineState, ReflectedRecords, ComputeRequest?) {
        let owner = try pipelineLibrary(for: request, in: source)
        return (try owner.prepared(request), owner.records, request)
    }

    func prepared(_ request: RenderRequest, in source: Pass.Library) throws(RenderingError) -> (any MTLRenderPipelineState, ReflectedRecords) {
        let owner = try pipelineLibrary(for: request, in: source)
        return (try owner.prepared(request), owner.records)
    }

    private func owner(of functions: [String], in source: Pass.Library) throws(RenderingError) -> PipelineLibrary {
        try RenderingError.require(source.injected.map { library in library.device === device } ?? true, .sameDevice)
        let names = Array(functions.uniqued())
        let injected = [source.injected].compactMap(\.self).map { library in Result<PipelineLibrary, RenderingError>.success(library) }
        let bundled = source.bundles.lazy.map { [self] bundle in Result { () throws(RenderingError) -> PipelineLibrary in try open(bundle, for: names.first).library } }
        var missing: [String]?
        let found = chain(injected, bundled).first { outcome in
            switch outcome {
            case .success(let library):
                let absent = names.filter { name in !library.holds(name) }
                missing = missing ?? (absent.first == names.first ? nil : absent)
                return absent.isEmpty
            case .failure: return true
            }
        }
        return try RenderingError.require(found?.get(), or: .functionNotFound(missing ?? Array(names.prefix(1))))
    }

    private func open(_ key: ShaderBundle, for entry: String? = nil) throws(RenderingError) -> Loaded {
        let (known, reserved) = libraries.withLock { libraries in
            let known = libraries[key]
            let opening = known ?? Deferred()
            libraries[key] = opening
            return (known, opening)
        }
        switch (known, known?.result) {
        case (nil, _):
            let outcome = Result { () throws(RenderingError) in try load(key) }
            switch outcome {
            case .success: ()
            case .failure: libraries.withLock { libraries in libraries[key] = nil }
            }
            reserved.resolve(with: outcome)
            return try outcome.get()
        case (.some, let outcome?): return try outcome.get()
        case (let opening?, nil):
            switch SubmissionWaits.current {
            case let waits?:
                let requirement = RenderingError.Requirement.preparedPipeline(entry ?? key.resources.bundleURL.lastPathComponent)
                return try waits.value(SubmissionWaits.Lookup(key, from: self, as: Loaded.self), requiring: requirement) { () async throws(RenderingError) in try await opening.value() }
            case nil: return try opening.wait().get()
            }
        }
    }

    private func load(_ key: ShaderBundle) throws(RenderingError) -> Loaded {
        let archives = pipelineArchive.map { folder in PipelineArchives(of: key, in: folder, device: device) }
        let library = try PipelineLibrary(
            device: device, bundle: key, capture: archives == nil ? [] : .captureBinaries, lookupArchives: archives?.load { url in try? device.pipelineArchive(at: url) } ?? [])
        return Loaded(library: library, archives: archives)
    }

    public func flushPipelineArchive() async throws(RenderingError) {
        let loaded = try libraries.withLock { libraries in libraries.values.compactMap(\.result) }.map { outcome throws(RenderingError) in try outcome.get() }
        let flushes = loaded.compactMap { entry in entry.archives.map { archives in (entry.library, archives) } }
        try await flushes.concurrentForEach(maxConcurrent: 1) { library, archives async throws(RenderingError) in try await library.flushArchive(to: archives) }
    }

    // --- [PREPARATION]

    public func prepare(_ passes: [Pass], on ring: FrameRing? = nil, bundle: ShaderBundle? = nil) async throws(RenderingError) {
        let (ring, library) = (try await recovered(ring), Pass.Library(bundle))
        let ready = try await compiled(passes, on: ring, library: library)
        _ = try await SubmissionWaits.retrying { waits async throws(RenderingError) in
            try await ring.turn.withLock { () async throws(RenderingError) in try waits.collecting(on: self) { () throws(RenderingError) in try program(ready.passes, on: ring, library: library) } }
        }
        try await flushPipelineArchive()
    }

    private func recovered(_ stated: FrameRing?) async throws(RenderingError) -> FrameRing {
        let ring = try stated.value(orMaking: offscreenRing)
        try RenderingError.require(ring.device === device, .sameDevice)
        try await ring.recoverFromFault()
        return ring
    }

    private func attempting<Value>(_ body: () throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        try await SubmissionWaits.retrying { waits async throws(RenderingError) in try waits.collecting(on: self, body) }
    }

    private func compiled(_ passes: [Pass], on ring: FrameRing, library: Pass.Library) async throws(RenderingError) -> (passes: [Pass], lease: TransientLease?) {
        let lease = passes.contains(where: \.isAsynchronous) ? ring.transients.lease() : nil
        let arrived =
            switch lease {
            case let lease?: try await arrived(passes, on: ring, in: lease)
            case nil: passes
            }
        let ready = try await attempting { () throws(RenderingError) in try prepared(arrived, library: library) }
        let compiled = try await Array(zip(arrived, ready)).concurrentMap { pass, ready async throws(RenderingError) in
            switch (ready, pass.operation) {
            case (let ready?, _): Pass(ready)
            case (nil, .model(let name, let tensors, let dimensions, let source)):
                Pass(try await self.prepareModel(name, tensors: tensors, dimensions: dimensions, library: self.owner(of: [name], in: source ?? library)))
            case (nil, _): pass
            }
        }
        return (compiled, lease)
    }

    private func arrived(_ passes: [Pass], on ring: FrameRing, in lease: TransientLease) async throws(RenderingError) -> [Pass] {
        let expanded = try await attempting { () throws(RenderingError) in try lease.children(of: passes) }
        return try await expanded.concurrentMap { [self] pass async throws(RenderingError) in
            switch pass.operation {
            case .awaited(let produce): return try await arrived(produced(produce, on: ring), on: ring, in: lease)
            default: return [pass]
            }
        }.flatMap(\.self)
    }

    private func produced(_ produce: @Sendable (Renderer, FrameRing) async throws(RenderingError) -> [Pass], on ring: FrameRing) async throws(RenderingError) -> [Pass] {
        try await Self.$active.withValue(self) { await Result { () async throws(RenderingError) in try await produce(self, ring) } }.get()
    }

    private func program(_ passes: [Pass], on ring: FrameRing, library: Pass.Library) throws(RenderingError) -> Program? {
        let lease = passes.contains(where: \.requiresPlacement) ? ring.transients.lease() : nil
        var changes = PlanChanges(revision: ring.historyRevision)
        let ready = try prepared(lease?.place(passes, changing: &changes, history: ring.history, library: library) ?? passes, library: library)
        let program = ready.compactMap(\.self)
        return program.count == ready.count ? Program(lease: lease, pending: Deque(program), changes: changes) : nil
    }

    fileprivate func prepared(_ passes: [Pass], library: Pass.Library) throws(RenderingError) -> [PreparedPass?] {
        try passes.map { pass in Result { () throws(RenderingError) in try PreparedPass(pass, renderer: self, library: library) } }.settled()
    }

    private func prepareModel(_ name: String, tensors: [Pass.Binding: any MTLTensor], dimensions: [Int: [Int]], library: PipelineLibrary) async throws(RenderingError) -> PreparedPass {
        let arguments = tensors.mapValues { tensor in Pass.Argument.tensor(tensor) }
        let bindings: [any MTLBinding] =
            switch library.library.reflection(functionName: name) {
            case let reflection?: reflection.bindings
            case nil: try await library.pipeline(for: ModelRequest(name, inputDimensions: dimensions)).reflection.bindings(\.bindings)
            }
        let inputs = bindings.compactMap { binding -> (Int, (actual: [Int], reflected: [Int]?))? in
            switch (binding as? any MTLTensorBinding, binding.access, arguments[binding]) {
            case (let tensor?, .readOnly, .tensor(let input)), (let tensor?, .readWrite, .tensor(let input)): (binding.index, (input.dimensions.extents, tensor.dimensions?.extents))
            default: nil
            }
        }
        let shapes = Dictionary(uniqueKeysWithValues: inputs)
        try RenderingError.require(dimensions.allSatisfy { index, stated in shapes[index]?.actual == stated }, .parameters)
        let specialized = shapes.compactMapKeyedValues { index, shape in dimensions[index] ?? (shape.reflected == shape.actual ? nil : shape.actual) }
        let pipeline = try await library.pipeline(for: ModelRequest(name, inputDimensions: specialized))
        let bound = try ReflectedArguments(pipeline.reflection.bindings(\.bindings), arguments: arguments, stages: .machineLearning, device: device, records: library.records)
        return PreparedPass(name) { graph throws(RenderingError) in
            let table = try bound.table(in: &graph.slot, residency: &graph.residency)
            let heap = try graph.slot.transients.intermediates(for: pipeline)
            try graph.machineLearningPass(label: name, usages: bound.usages + [PassResourceUsage(resource: heap, access: .readWrite(stages: .machineLearning))]) { scope in
                scope.setPipelineState(pipeline)
                scope.setArgumentTable(table)
                scope.dispatchNetwork(intermediatesHeap: heap)
            }
        }
    }

    // --- [SUBMISSION]

    public func submit(
        _ passes: [Pass], on ring: FrameRing? = nil, bundle: ShaderBundle? = nil, drawable: (any CAMetalDrawable)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil,
        after producers: [GPUSubmission] = [], waitingFor: [QueueEventWait] = [], signaling: [QueueEventSignal] = [], measurePasses: Bool = false, pace: scheduling_pace = scheduling_pace.frame,
        validate: @Sendable () throws(RenderingError) -> Void = {}
    ) async throws(RenderingError) -> GPUSubmission {
        let ring = try await recovered(ring)
        let revision = ring.historyRevision
        try await GPUSubmission.awaitSuccess(of: producers)
        let request = SubmissionRequest(
            pace: scheduling_pace_resolve(pace), drawable: drawable, presentation: presentation, label: label, signaling: signaling, renderer: self, library: Pass.Library(bundle))
        return try await submit(passes, on: ring, at: revision, request, waitingFor: waitingFor, measured: measurePasses, validate: validate)
    }

    private func submit(
        _ passes: [Pass], on ring: FrameRing, at revision: UInt64, _ request: SubmissionRequest, waitingFor events: [QueueEventWait] = [], measured: Bool,
        validate: () throws(RenderingError) -> Void = {}
    ) async throws(RenderingError) -> GPUSubmission {
        func requireCurrent() throws(RenderingError) {
            try ring.requireHistory(revision)
            try validate()
        }
        try requireCurrent()
        let (ready, prior) = try await PriorCommands.collecting { () async throws(RenderingError) in try await compiled(passes, on: ring, library: request.library) }
        try await ring.waitForEvents(events)
        func record(_ held: Program?, collecting waits: SubmissionWaits) async throws(RenderingError) -> (ticket: GPUSubmission, program: Program) {
            try requireCurrent()
            var program = try held.value(orMaking: { () throws(RenderingError) in
                try RenderingError.require(waits.collecting(on: self) { () throws(RenderingError) in try self.program(ready.passes, on: ring, library: request.library) }, or: .unmet(.requiredInput))
            })
            program.changes = held?.changes.following() ?? program.changes
            let command = pacer.next(of: &program.pending, within: TimeInterval(request.pace.command))
            var part = timed(request, works: command.map(\.work))
            (part.isFirst, part.isFinal) = (held == nil, program.pending.isEmpty)
            let ticket = try await ring.submit(part, at: revision, collecting: waits) { graph throws(RenderingError) in
                try validate()
                ready.lease.map { lease in graph.retain(object: lease) }
                try program.encode(command, into: &graph, label: request.label, isMeasured: measured)
                try validate()
            }
            return (ticket, program)
        }
        func send(_ held: Program?) async throws(RenderingError) -> (ticket: GPUSubmission, program: Program) {
            try await SubmissionWaits.retrying { waits async throws(RenderingError) in
                try await ring.waitingForMemory { () async throws(RenderingError) in try await ring.turn.withLock { () async throws(RenderingError) in try await record(held, collecting: waits) } }
            }
        }
        var earlier = prior
        var sent = try await send(nil)
        func advance() async throws(RenderingError) -> (ticket: GPUSubmission, program: Program)? {
            switch sent.program.pending.first {
            case nil: return nil
            case .some:
                earlier.append(try await sent.ticket.completion())
                return try await send(sent.program)
            }
        }
        do throws(RenderingError) { while let next = try await advance() { sent = next } } catch {
            sent.program.changes.relinquish(.abandoned)
            request.drawable.map(ring.commandQueue.signalDrawable)
            throw error
        }
        return sent.ticket.following(earlier)
    }

    public func trySubmit(
        _ passes: [Pass], on ring: FrameRing, bundle: ShaderBundle? = nil, drawable: (any CAMetalDrawable)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil,
        validate: () throws(RenderingError) -> Void = {}
    ) throws(RenderingError) -> FrameAttempt {
        try RenderingError.require(ring.device === device, .sameDevice)
        let library = Pass.Library(bundle)
        func attempt() throws(RenderingError) -> FrameAttempt {
            let waits = SubmissionWaits()
            try validate()
            let request = SubmissionRequest(pace: scheduling_pace_resolve(.frame), presentation: presentation, label: label, renderer: self, library: library)
            switch try waits.collecting(on: self, { () throws(RenderingError) in try program(passes, on: ring, library: library) }) {
            case nil: return .mustWait
            case var program?:
                let command = pacer.next(of: &program.pending, within: TimeInterval(request.pace.command))
                switch program.pending.first {
                case .some: return .mustWait
                case nil:
                    let ticket = try ring.trySubmit(timed(request, works: command.map(\.work)), drawable: drawable.map { drawable in { drawable } }, collecting: waits) {
                        graph throws(RenderingError) in
                        try program.encode(command, into: &graph, label: label, isMeasured: false)
                        try validate()
                    }
                    return ticket.map(FrameAttempt.submitted) ?? .skipped
                }
            }
        }
        do throws(RenderingError) { return try ring.turn.withLockIfAvailable(attempt) ?? .skipped } catch .unmet(.exclusiveFrame) { return .skipped }
    }

    private func timed(_ request: SubmissionRequest, works: [CommandCosts.Work]) -> SubmissionRequest {
        var request = request
        request.ended = { [pacer] feedback in
            let measured = feedback.end - feedback.start
            pacer.record(works, in: measured > 0 || works.count != 1 ? measured : feedback.occupied)
        }
        return request
    }

    // --- [EXECUTION]

    public func run(_ passes: [Pass], bundle: ShaderBundle? = nil, measurePasses: Bool = false) async throws(RenderingError) -> GPUCommitMetrics {
        let ticket = try await submit(passes, bundle: bundle, measurePasses: measurePasses)
        return try await ticket.completion()
    }

    public func run(bundle: ShaderBundle? = nil, measurePasses: Bool = false, @ListBuilder<Pass> _ passes: () throws(RenderingError) -> [Pass]) async throws(RenderingError) -> GPUCommitMetrics {
        try await run(bundle: bundle, measured: measurePasses) { _ throws(RenderingError) in try passes() }
    }

    public func frame(for target: any MTLTexture, at time: Double, on ring: FrameRing? = nil) -> Frame { Frame(target: target, time: time, history: (ring ?? offscreen).history) }

    public func render(
        into target: any MTLTexture, at time: Double, bundle: ShaderBundle? = nil, @ListBuilder<Pass> _ passes: (Frame) throws(RenderingError) -> [Pass]
    ) async throws(RenderingError) -> GPUCommitMetrics {
        try RenderingError.require(target.device === device, .sameDevice)
        return try await run(bundle: bundle, measured: false) { ring throws(RenderingError) in try passes(frame(for: target, at: time, on: ring)) }
    }

    private func run(bundle: ShaderBundle?, measured: Bool, building make: (FrameRing) throws(RenderingError) -> [Pass]) async throws(RenderingError) -> GPUCommitMetrics {
        let ring = try await recovered(nil)
        let revision = ring.historyRevision
        let passes = try await attempting { () throws(RenderingError) in try make(ring) }
        let request = SubmissionRequest(pace: scheduling_pace_resolve(.frame), renderer: self, library: Pass.Library(bundle))
        let ticket = try await submit(passes, on: ring, at: revision, request, measured: measured)
        return try await ticket.completion()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Renderer? {
    package func orShared(for device: (any MTLDevice)? = nil) throws(RenderingError) -> Renderer {
        switch (self, device) {
        case (let renderer?, let device?) where renderer.device !== device: throw .unmet(.sameDevice)
        case (let renderer?, _): renderer
        case (nil, let device?): try Renderer.shared(for: device)
        case (nil, nil): try Renderer.shared
        }
    }
}

extension Pass {
    fileprivate var requiresPlacement: Bool {
        switch operation {
        case .transient, .plan: true
        default: false
        }
    }

    var isAsynchronous: Bool {
        switch operation {
        case .awaited, .model, .transient: true
        case .compute, .render, .transfer, .recorded, .plan, .prepared: false
        }
    }

    fileprivate var isOpaque: Bool {
        switch operation {
        case .recorded, .awaited, .transient: true
        case .compute, .render, .transfer, .model, .plan, .prepared: false
        }
    }
}

extension PassGraph {
    public mutating func encode(_ pass: Pass, using library: PipelineLibrary? = nil, bundle: ShaderBundle? = nil, label: String? = nil) throws(RenderingError) {
        try encode([pass], using: library, bundle: bundle, label: label)
    }

    public mutating func encode(_ passes: [Pass], using library: PipelineLibrary? = nil, bundle: ShaderBundle? = nil, label: String? = nil) throws(RenderingError) {
        let (inherited, selected) = (defaultLibrary, try renderer)
        defaultLibrary = library.map(Pass.Library.pipeline) ?? bundle.map { bundle in Pass.Library.bundle(bundle) } ?? inherited
        defer { defaultLibrary = inherited }
        try recording { graph throws(RenderingError) in
            try Renderer.$active.withValue(selected) { Result { () throws(RenderingError) in try graph.encode(passes, with: selected, label: label) } }.get()
        }
    }

    private mutating func encode(_ passes: [Pass], with renderer: Renderer, label: String?) throws(RenderingError) {
        try passes.chunked { first, second in !first.isOpaque && !second.isOpaque }.forEach { group throws(RenderingError) in
            switch group.first?.operation {
            case .transient(let lend):
                let (memory, children) = try lend(&slot.transients)
                defer { slot.transients.giveBack(memory) }
                try encode(children.get(), with: renderer, label: label)
            default:
                let placed = try Pass.placing(Array(group), in: &slot.transients, changing: &plans, history: history, library: defaultLibrary)
                let ready = try renderer.prepared(placed, library: defaultLibrary)
                let prepared = ready.compactMap(\.self)
                try RenderingError.require(prepared.count == ready.count, .requiredInput)
                try PreparedPass.encode(prepared, into: &self, label: label)
            }
        }
    }
}
