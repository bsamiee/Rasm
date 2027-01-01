internal import Algorithms
internal import Concurrency
internal import DequeModule
private import Dispatch
internal import Encoding
public import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import QuartzCore
public import SchedulingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class Renderer: Sendable {
    @MemberwiseInit(.public) public struct Limits: Equatable, Sendable {
        public var measurementSide: UInt16 = 1_024
        public var distributions: Int = 256
        public var images: Int = 64
        public var imageBytes: Int = 256 << 20
        public var samples: Int = 16
        public var sampleBytes: Int = 64 << 20
        public var commandCosts: Int = 1_024
        public var planIntervals: Int = 64
        public var pipelines: PipelineLibrary.CacheLimits = .init()
    }

    public enum FrameAttempt: Sendable {
        case submitted(GPUSubmission)
        case skipped
        case mustWait
    }

    private struct Program: Sendable {
        let leases: [TransientLease]
        var pending: Deque<PreparedPass>
        var changes: PlanChanges

        mutating func encode(_ command: [PreparedPass], into graph: inout PassGraph, label: String?, isMeasured: Bool) throws(RenderingError) {
            graph.plans = changes
            leases.forEach { graph.retain(object: $0) }
            let measurements = isMeasured && !command.isEmpty ? graph.measurePasses(labels: command.map(\.label)) : nil
            try PreparedPass.encode(command, into: &graph, label: label, measuring: measurements?.heap)
            changes = graph.plans
        }
    }

    private static let renderers = Mutex<[ObjectIdentifier: Deferred<Renderer, RenderingError>]>([:])
    package static let defaultDevice = MTLCreateSystemDefaultDevice()
    @TaskLocal static var active: Renderer?

    public let device: any MTLDevice
    let fieldDistributions: FieldDistributions
    let fieldUploads: FieldUploads

    private let makeRing: @Sendable () throws(RenderingError) -> FrameRing
    private let pipelineLimits: PipelineLibrary.CacheLimits
    private let ring: Mutex<FrameRing>
    private let pacer: CommandPacer
    private let libraries = Mutex<[ShaderBundle: Deferred<(library: PipelineLibrary, archives: PipelineArchives?), RenderingError>]>([:])
    private let pipelineArchive: URL?

    public convenience init(device: any MTLDevice, configuration: FrameRing.Configuration = .standard, pipelineArchive: URL? = nil, limits: Limits = .init()) throws(RenderingError) {
        try self.init(device: device, configuration: configuration, pipelineArchive: pipelineArchive, limits: limits, access: .process)
    }

    init(device: any MTLDevice, configuration: FrameRing.Configuration, pipelineArchive: URL? = nil, limits: Limits = .init(), access: GPUAccess) throws(RenderingError) {
        (self.device, self.pipelineArchive) = (device, pipelineArchive)
        fieldDistributions = FieldDistributions(limits: limits)
        fieldUploads = FieldUploads(limits: limits)
        pacer = CommandPacer(limit: limits.commandCosts)
        pipelineLimits = limits.pipelines
        makeRing = { [fieldUploads, planIntervals = limits.planIntervals] () throws(RenderingError) in
            try FrameRing(device: device, configuration: configuration, access: access, uploads: fieldUploads, planIntervals: planIntervals)
        }
        ring = Mutex(try makeRing())
    }

    public var offscreen: FrameRing { ring.withLock(\.self) }

    public static var shared: Renderer { get throws(RenderingError) { try shared(for: RenderingError.require(defaultDevice, or: .unavailable(.device))) } }

    public static func shared(for device: any MTLDevice) throws(RenderingError) -> Renderer {
        try renderers.open(ObjectIdentifier(device), requiring: .requiredInput) { () throws(RenderingError) in try Renderer(device: device, pipelineArchive: PipelineArchives.sharedDirectory) }
    }

    static func current(for device: (any MTLDevice)?) throws(RenderingError) -> Renderer { try active.orShared(for: device) }

    static func sharedUploads(on device: any MTLDevice) -> FieldUploads? { renderers.withLock { $0[ObjectIdentifier(device)] }?.result?.success?.fieldUploads }

    package func offscreenRing() throws(RenderingError) -> FrameRing {
        let current = offscreen
        func replace() throws(RenderingError) -> FrameRing {
            let replacement = try makeRing()
            defer { extendLifetime((current, replacement)) }
            return ring.withLock { held in
                held = held === current ? replacement : held
                return held
            }
        }
        return try current.needsReplacement ? replace() : current
    }

    // --- [LIBRARIES] -------------------------------------------------------------------

    public func pipelineLibrary(bundle: ShaderBundle? = nil) throws(RenderingError) -> PipelineLibrary { try open(bundle ?? .rendering) }

    public func pipelineLibrary(opening bundle: ShaderBundle) async throws(RenderingError) -> PipelineLibrary { try await resolving(.bundle(bundle)) }

    public func pipeline(for request: ComputeRequest, in source: Pass.Library = .rendering) async throws(RenderingError) -> any MTLComputePipelineState {
        try await resolving(source, for: request.requiredFunctions).pipeline(for: request)
    }

    public func pipeline(
        for request: RenderRequest, in source: Pass.Library = .rendering, specializing base: (any MTLRenderPipelineState)? = nil
    ) async throws(RenderingError) -> any MTLRenderPipelineState { try await resolving(source, for: request.requiredFunctions).pipeline(for: request, specializing: base) }

    public func pipeline(for request: ModelRequest, in source: Pass.Library = .rendering) async throws(RenderingError) -> any MTL4MachineLearningPipelineState {
        try await resolving(source, for: [request.function]).pipeline(for: request)
    }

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

    private func resolving(_ source: Pass.Library, for functions: [String] = []) async throws(RenderingError) -> PipelineLibrary {
        try RenderingError.checkCancellation()
        switch source {
        case .pipeline(let library) where functions.allSatisfy(library.holds):
            try RenderingError.require(library.device === device, .sameDevice)
            return library
        default: break
        }
        let resolved = try await withTaskExecutorPreference(DispatchQueue.global(), isolation: nil) { () async throws(RenderingError) in
            try await SubmissionWaits.retrying { waits async throws(RenderingError) in try waits.collecting(on: self) { () throws(RenderingError) in try self.owner(of: functions, in: source) } }
        }
        try RenderingError.checkCancellation()
        return resolved
    }

    private func owner(of functions: [String], in source: Pass.Library) throws(RenderingError) -> PipelineLibrary {
        try RenderingError.require(source.injected.map { library in library.device === device } ?? true, .sameDevice)
        var partial: PipelineLibrary?
        func candidate(_ library: PipelineLibrary) -> Result<PipelineLibrary, RenderingError>? {
            switch functions.firstIndex(where: { name in !library.holds(name) }) {
            case nil: return .success(library)
            case .some(functions.startIndex): return nil
            default:
                partial = partial ?? library
                return nil
            }
        }
        let found =
            source.injected.flatMap(candidate)
            ?? source.bundles.firstNonNil { bundle in do throws(RenderingError) { return candidate(try open(bundle, for: functions.first)) } catch { return .failure(error) } }
        return try RenderingError.require(found?.get(), or: .functionNotFound(partial.map { library in Array(functions.lazy.filter { !library.holds($0) }.uniqued()) } ?? Array(functions.prefix(1))))
    }

    private func open(_ key: ShaderBundle, for entry: String? = nil) throws(RenderingError) -> PipelineLibrary {
        try libraries.open(key, requiring: .preparedPipeline(entry ?? key.resources.bundleURL.lastPathComponent)) { () throws(RenderingError) in
            let archives = pipelineArchive.map { folder in PipelineArchives(of: key, in: folder, device: device) }
            let library = try PipelineLibrary(
                device: device, bundle: key, capture: archives == nil ? [] : .captureBinaries, lookupArchives: archives?.load { url in try? device.pipelineArchive(at: url) } ?? [],
                cacheLimits: pipelineLimits)
            return (library, archives)
        }.library
    }

    public func flushPipelineArchive() async throws(RenderingError) {
        let loaded = try libraries.withLock(\.values).lazy.compactMap(\.result).settled()
        let flushes = loaded.compactMap { entry in entry.archives.map { archives in (entry.library, archives) } }
        try await flushes.concurrentForEach(maxConcurrent: 1) { library, archives async throws(RenderingError) in try await library.flushArchive(to: archives) }
    }

    // --- [PREPARATION] -----------------------------------------------------------------

    public func prepare(_ passes: [Pass], on ring: FrameRing? = nil, bundle: ShaderBundle? = nil) async throws(RenderingError) {
        let (ring, revision) = try await recovered(ring)
        let assemble = try await compiled(passes, on: ring, at: revision, library: Pass.Library(bundle))
        let ready = try await SubmissionWaits.retrying { waits async throws(RenderingError) in
            try await ring.turn.withLock { () async throws(RenderingError) in
                try ring.requireHistory(revision)
                return try waits.collecting(on: self) { () throws(RenderingError) in try assemble(ring) }
            }
        }
        extendLifetime(ready)
        try ring.requireHistory(revision)
        try await flushPipelineArchive()
    }

    private func recovered(_ stated: FrameRing?) async throws(RenderingError) -> (FrameRing, UInt64) {
        let ring = try stated.value(orMaking: offscreenRing)
        try RenderingError.require(ring.device === device, .sameDevice)
        try await ring.recoverFromFault()
        return (ring, ring.historyRevision)
    }

    private func attempting<Value>(on ring: FrameRing, at revision: UInt64, _ body: () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        try await SubmissionWaits.retrying { waits async throws(RenderingError) in
            try ring.requireHistory(revision)
            return try await Self.$active.withValue(self) { await SubmissionWaits.$current.withValue(waits) { await Result(catching: body) } }.get()
        }
    }

    private func compiled(_ passes: [Pass], on ring: FrameRing, at revision: UInt64, library: Pass.Library) async throws(RenderingError) -> @Sendable (FrameRing) throws(RenderingError) -> Program {
        let lease = passes.contains(where: \.isAsynchronous) ? ring.transients.lease() : nil
        let expanded =
            switch lease {
            case let lease?: try await arrived(passes, on: ring, at: revision, in: lease, library: library)
            case nil: passes
            }
        let ready = try await attempting(on: ring, at: revision) { () throws(RenderingError) in try prepared(expanded, library: library) }
        let leases = lease.map { [$0] } ?? []
        switch ready.firstIndex(where: { $0 == nil }) {
        case nil: return { _ in Program(leases: leases, pending: Deque(ready.lazy.compactMap(\.self)), changes: PlanChanges(revision: revision)) }
        case .some:
            let pending = zip(expanded, ready).map { pass, command in command.map(Pass.init) ?? pass }
            return { [self] ring throws(RenderingError) in try RenderingError.require(program(pending, on: ring, library: library, retaining: leases), or: .unmet(.requiredInput)) }
        }
    }

    private func arrived(_ passes: [Pass], on ring: FrameRing, at revision: UInt64, in lease: TransientLease, library: Pass.Library) async throws(RenderingError) -> [Pass] {
        let expanded = try await attempting(on: ring, at: revision) { () throws(RenderingError) in try lease.children(of: passes) }
        return try await expanded.concurrentMap(reusing: { pass in pass.isAsynchronous ? nil : [pass] }) { [self] pass async throws(RenderingError) in
            switch pass.operation {
            case .awaited(let produce):
                let children = try await attempting(on: ring, at: revision) { () async throws(RenderingError) in try await produce(self, ring) }
                return try await arrived(children, on: ring, at: revision, in: lease, library: library)
            case .model(let request, let tensors, let source):
                try ring.requireHistory(revision)
                return [Pass(try await prepareModel(request, tensors: tensors, library: source ?? library))]
            default: return [pass]
            }
        }.flatMap(\.self)
    }

    private func program(_ passes: [Pass], on ring: FrameRing, library: Pass.Library, retaining leases: [TransientLease] = []) throws(RenderingError) -> Program? {
        var changes = PlanChanges(revision: ring.historyRevision)
        let lease = passes.contains(where: \.requiresPlacement) ? ring.transients.lease() : nil
        let placed = try lease?.place(passes, changing: &changes, history: ring.history, library: library) ?? passes
        return try commands(placed, library: library).map { Program(leases: lease.map { leases + [$0] } ?? leases, pending: Deque($0), changes: changes) }
    }

    private func prepared(_ passes: [Pass], library: Pass.Library) throws(RenderingError) -> [PreparedPass?] {
        try passes.lazy.map { pass in Result { () throws(RenderingError) in try PreparedPass(pass, renderer: self, library: library) } }.settled()
    }

    fileprivate func commands(_ passes: [Pass], library: Pass.Library) throws(RenderingError) -> [PreparedPass]? {
        let commands = try prepared(passes, library: library).compactMap(\.self)
        return commands.count == passes.count ? commands : nil
    }

    private func prepareModel(_ request: ModelRequest, tensors: [Pass.Binding: any MTLTensor], library source: Pass.Library) async throws(RenderingError) -> PreparedPass {
        let (name, dimensions) = (request.function, request.inputDimensions)
        let library = try await resolving(source, for: [name])
        let arguments = tensors.mapValues(Pass.Argument.tensor)
        let reflection = library.library.reflection(functionName: name)
        let initial = try await reflection == nil ? library.pipeline(for: request) : nil
        let bindings = try RenderingError.require(reflection?.bindings ?? initial?.reflection?.bindings, or: .unmet(.bindingReflection))
        let inputs = bindings.compactMap { binding -> (Int, (actual: [Int], reflected: [Int]?))? in
            switch (binding as? any MTLTensorBinding, binding.access, arguments[binding]) {
            case (let tensor?, .readOnly, .tensor(let input)), (let tensor?, .readWrite, .tensor(let input)): (binding.index, (input.dimensions.extents, tensor.dimensions?.extents))
            default: nil
            }
        }
        let shapes = Dictionary(inputs) { first, _ in first }
        try RenderingError.require(shapes.count == inputs.count && dimensions.allSatisfy { index, stated in shapes[index]?.actual == stated }, .parameters)
        let specialized = shapes.compactMapKeyedValues { index, shape in dimensions[index] ?? (shape.reflected == shape.actual ? nil : shape.actual) }
        let pipeline =
            switch initial {
            case let initial? where specialized == dimensions: initial
            default: try await library.pipeline(for: ModelRequest(name, inputDimensions: specialized))
            }
        let bound = try ReflectedArguments(pipeline.reflection.bindings(\.bindings), arguments: arguments, stages: .machineLearning, device: device, records: library.records)
        return PreparedPass(name) { graph throws(RenderingError) in
            let table = try bound.table(in: &graph.slot, residency: &graph.residency)
            let heap = try graph.slot.transients.intermediates(for: pipeline)
            try graph.machineLearningPass(label: name) { scope in
                scope.setPipelineState(pipeline)
                scope.setArgumentTable(table)
                scope.dispatchNetwork(intermediatesHeap: heap, usages: bound.usages)
            }
        }
    }

    // --- [SUBMISSION] ------------------------------------------------------------------

    public func submit(
        _ passes: [Pass], on ring: FrameRing? = nil, bundle: ShaderBundle? = nil, drawable: (any CAMetalDrawable)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil,
        after producers: [GPUSubmission] = [], waitingFor: [QueueEventWait] = [], signaling: [QueueEventSignal] = [], measurePasses: Bool = false, pace: scheduling_pace = scheduling_pace.frame,
        validate: @Sendable () throws(RenderingError) -> Void = {}
    ) async throws(RenderingError) -> GPUSubmission {
        let (ring, revision) = try await recovered(ring)
        try await GPUSubmission.awaitSuccess(of: producers)
        let request = SubmissionRequest(
            pace: scheduling_pace_resolve(pace), drawable: drawable, presentation: presentation, label: label, signaling: signaling, renderer: self, library: Pass.Library(bundle))
        return try await submit(passes, on: ring, at: revision, request, waitingFor: waitingFor, measured: measurePasses, validate: validate)
    }

    private func submit(
        _ passes: [Pass], on ring: FrameRing, at revision: UInt64, _ request: SubmissionRequest, waitingFor events: [QueueEventWait] = [], measured: Bool,
        validate: () throws(RenderingError) -> Void = {}
    ) async throws(RenderingError) -> GPUSubmission {
        try await attempting(on: ring, at: revision) { () throws(RenderingError) in try validate() }
        let (assemble, prior) = try await PriorCommands.collecting { () async throws(RenderingError) in try await compiled(passes, on: ring, at: revision, library: request.library) }
        try await ring.waitForEvents(events)
        func record(_ held: Program?, collecting waits: SubmissionWaits) async throws(RenderingError) -> (ticket: GPUSubmission, program: Program) {
            var program = try waits.collecting(on: self) { () throws(RenderingError) in
                try ring.requireHistory(revision)
                try validate()
                return try held.value { () throws(RenderingError) in try assemble(ring) }
            }
            program.changes = held?.changes.following() ?? program.changes
            let (part, command) = next(request, from: &program, first: held == nil)
            let ticket = try await ring.submit(part, at: revision, collecting: waits) { graph throws(RenderingError) in
                try validate()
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
        do throws(RenderingError) {
            while let completed = try await (sent.program.pending.isEmpty ? nil : sent.ticket)?.completion() {
                earlier.append(completed)
                sent = try await send(sent.program)
            }
        } catch {
            sent.program.changes.relinquish(.abandoned)
            switch request.drawable {
            case let drawable?: ring.commandQueue.signalDrawable(drawable)
            case nil: break
            }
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
        let waits = SubmissionWaits()
        func attempt() throws(RenderingError) -> FrameAttempt {
            let request = SubmissionRequest(pace: scheduling_pace_resolve(.frame), presentation: presentation, label: label, renderer: self, library: library)
            let prepared = try waits.collecting(on: self) { () throws(RenderingError) in
                try validate()
                return try program(passes, on: ring, library: library)
            }
            switch prepared {
            case nil: return .mustWait
            case var program?:
                let (part, command) = next(request, from: &program, first: true)
                func record(_ graph: inout PassGraph) throws(RenderingError) {
                    try program.encode(command, into: &graph, label: label, isMeasured: false)
                    try validate()
                }
                return try part.isFinal ? ring.trySubmit(part, drawable: drawable.map { drawable in { drawable } }, collecting: waits, record).map(FrameAttempt.submitted) ?? .skipped : .mustWait
            }
        }
        do throws(RenderingError) { return try ring.turn.withLockIfAvailable(attempt) ?? .skipped } catch .unmet(.exclusiveFrame) { return .skipped } catch let error where waits.blocks(error) {
            return .mustWait
        }
    }

    private func next(_ request: SubmissionRequest, from program: inout Program, first: Bool) -> (SubmissionRequest, [PreparedPass]) {
        let command = pacer.next(of: &program.pending, within: TimeInterval(request.pace.command))
        var request = request
        (request.isFirst, request.isFinal) = (first, program.pending.isEmpty)
        request.ended = { [pacer, works = command.map(\.work)] feedback in
            let measured = feedback.end - feedback.start
            pacer.record(works, in: measured > 0 || works.count != 1 ? measured : feedback.occupied)
        }
        return (request, command)
    }

    // --- [EXECUTION] -------------------------------------------------------------------

    public func run(_ passes: [Pass], bundle: ShaderBundle? = nil, measurePasses: Bool = false) async throws(RenderingError) -> GPUCommitMetrics {
        let ticket = try await submit(passes, bundle: bundle, measurePasses: measurePasses)
        return try await ticket.completion()
    }

    public func run(bundle: ShaderBundle? = nil, measurePasses: Bool = false, @ListBuilder<Pass> _ passes: () throws(RenderingError) -> [Pass]) async throws(RenderingError) -> GPUCommitMetrics {
        try await run(bundle: bundle, measured: measurePasses) { _ throws(RenderingError) in try passes() }
    }

    public func frame(for target: any MTLTexture, at time: Double, on ring: FrameRing? = nil) -> Frame { Frame(target: target, time: time, history: (ring ?? offscreen).history) }

    public func render(
        into target: any MTLTexture, at time: Double, bundle: ShaderBundle? = nil, measurePasses: Bool = false, @ListBuilder<Pass> _ passes: (Frame) throws(RenderingError) -> [Pass]
    ) async throws(RenderingError) -> GPUCommitMetrics {
        try RenderingError.require(target.device === device, .sameDevice)
        return try await run(bundle: bundle, measured: measurePasses) { ring throws(RenderingError) in try passes(frame(for: target, at: time, on: ring)) }
    }

    private func run(bundle: ShaderBundle?, measured: Bool, building make: (FrameRing) throws(RenderingError) -> [Pass]) async throws(RenderingError) -> GPUCommitMetrics {
        let (ring, revision) = try await recovered(nil)
        let passes = try await attempting(on: ring, at: revision) { () throws(RenderingError) in try make(ring) }
        let request = SubmissionRequest(pace: scheduling_pace_resolve(.frame), renderer: self, library: Pass.Library(bundle))
        let ticket = try await submit(passes, on: ring, at: revision, request, measured: measured)
        return try await ticket.completion()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Mutex {
    fileprivate borrowing func open<Key: Hashable & Sendable, Item: Sendable>(
        _ key: Key, requiring requirement: @autoclosure () -> RenderingError.Requirement, _ make: () throws(RenderingError) -> Item
    ) throws(RenderingError) -> Item where Value == [Key: Deferred<Item, RenderingError>] {
        let (answer, owns) = withLock { entries in
            switch entries[key] {
            case let existing?: return (existing, false)
            case nil:
                let answer = Deferred<Item, RenderingError>()
                entries[key] = answer
                return (answer, true)
            }
        }
        switch answer.result {
        case let result?: return try result.get()
        case nil where owns:
            let result = Result(catching: make).mapError { error in
                withLock { $0[key] = nil }
                return error
            }
            answer.resolve(with: result)
            return try result.get()
        case nil:
            switch SubmissionWaits.current {
            case let waits?: return try waits.value(.init(key, from: answer, as: Item.self), requiring: requirement(), answer.value)
            case nil: return try answer.wait().get()
            }
        }
    }
}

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
        try encode(using: library, bundle: bundle, label: label) { _ in passes }
    }

    public mutating func encode(
        using library: PipelineLibrary? = nil, bundle: ShaderBundle? = nil, label: String? = nil, @ListBuilder<Pass> _ passes: (inout PassGraph) throws(RenderingError) -> [Pass]
    ) throws(RenderingError) {
        let (inherited, selected) = (defaultLibrary, try renderer)
        defaultLibrary = library.map(Pass.Library.pipeline) ?? bundle.map { bundle in Pass.Library.bundle(bundle) } ?? inherited
        defer { defaultLibrary = inherited }
        try recording { graph throws(RenderingError) in
            try Renderer.$active.withValue(selected) {
                Result { () throws(RenderingError) in
                    let built = try passes(&graph)
                    try graph.encode(built, with: selected, label: label)
                }
            }.get()
        }
    }

    private mutating func encode(_ passes: [Pass], with renderer: Renderer, label: String?) throws(RenderingError) {
        try passes.lazy.chunked { first, second in !first.isOpaque && !second.isOpaque }.forEach { group throws(RenderingError) in
            switch group.first?.operation {
            case .transient(let lend):
                let (memory, children) = try lend(&slot.transients)
                defer { slot.transients.giveBack(memory) }
                try encode(children.get(), with: renderer, label: label)
            default:
                let placed = try Pass.placing(Array(group), in: &slot.transients, changing: &plans, history: history, library: defaultLibrary)
                let prepared = try RenderingError.require(renderer.commands(placed, library: defaultLibrary), or: .unmet(.requiredInput))
                try PreparedPass.encode(prepared, into: &self, label: label)
            }
        }
    }
}
