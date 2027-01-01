internal import Algorithms
internal import Encoding
@unsafe @preconcurrency internal import Metal
internal import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct PreparedPass: Sendable {
    private enum Body: Sendable {
        case command(ComputeCommand)
        case encoded(@Sendable (inout PassGraph) throws(RenderingError) -> Void)
    }

    let label: String
    let work: CommandCosts.Work
    private let body: Body
    private let weight: Double
    private let cut: scheduling_axis_flags

    init(_ label: String, amount: Double = 1, _ encode: @escaping @Sendable (inout PassGraph) throws(RenderingError) -> Void) {
        self.label = label
        work = CommandCosts.Work(.pass(label), amount)
        body = .encoded(encode)
        (weight, cut) = (1, [])
    }

    init?(_ pass: Pass, renderer: Renderer, library: Pass.Library) throws(RenderingError) {
        let device = renderer.device
        switch pass.operation {
        case .compute(let shader, let arguments, let grid):
            let (pipeline, records, request): (any MTLComputePipelineState, ReflectedRecords, ComputeRequest?) =
                switch shader {
                case .request(let request, let source): try renderer.prepared(request, in: source ?? library)
                case .compiled(let pipeline): (pipeline, ReflectedRecords(), nil)
                }
            let isWhole: Bool =
                switch grid {
                case .cooperative: true
                default: request?.optimizeForPersistentKernel == true
                }
            let command = try ComputeCommand(pipeline, request: request, records: records, arguments: arguments, grid: grid, pass: pass, device: device)
            self.init(request?.function ?? pipeline.label ?? "Compiled compute", command, weight: pass.weight, cut: isWhole ? [] : pass.cut)
        case .render(let render, let commands):
            let descriptor = try render.snapshot()
            descriptor.supportColorAttachmentMapping = descriptor.supportColorAttachmentMapping || commands.contains(where: \.mapsAttachments)
            let attachments = try RenderAttachments(descriptor, device: device, stages: commands.lazy.map(\.invocation).attachmentStages)
            let area = Double(attachments.extent.x) * Double(attachments.extent.y) * Double(attachments.layers)
            var tracker = BarrierTracker()
            let prepared = try commands.map { command in
                Result { () throws(RenderingError) in try RenderCommand(command, attachments: attachments, renderer: renderer, library: library, after: &tracker) }
            }.settled()
            let segments = try RenderCommand.segments(prepared, of: descriptor, label: render.label, outputs: attachments, device: device)
            self.init(render.label, amount: pass.weight * max(area, prepared.reduce(0) { total, command in total + command.amount })) { graph throws(RenderingError) in
                try segments.forEach { segment throws(RenderingError) in try segment.encode(into: &graph) }
            }
        case .transfer(let transfer): self.init(transfer.label, try ComputeCommand(transfer, device: device))
        case .recorded(let label, let target, let record):
            try RenderingError.require(target.map { texture in texture.device === device } ?? true, .sameDevice)
            self.init(label, amount: pass.weight * (target.map { texture in texture.wholeSize.count * Double(texture.sliceCount) } ?? 1), record)
        case .prepared(let known): self = known
        case .model, .plan, .transient, .awaited: return nil
        }
    }

    private init(_ label: String, _ command: ComputeCommand, weight: Double = 1, cut: scheduling_axis_flags = []) {
        self.label = label
        (self.weight, self.cut) = (weight, cut)
        body = .command(command)
        work =
            switch command {
            case .dispatch(let pipeline, _, let launch): CommandCosts.Work(.pipeline(pipeline), weight * launch.amount)
            case .transfer(let transfer, _): CommandCosts.Work(.transfer, transfer.bytes)
            }
    }

    private var command: ComputeCommand? {
        switch body {
        case .command(let command): command
        case .encoded: nil
        }
    }

    private func batches(separatingBlits: Bool) -> Bool {
        switch body {
        case .encoded: false
        case .command(.dispatch): true
        case .command(.transfer(_, let usages)): !separatingBlits || usages.first?.access.stages != .blit
        }
    }

    func split(where fits: (CommandCosts.Work) -> Bool) -> [Self] {
        switch body {
        case .command(.dispatch(let pipeline, let arguments, let launch)) where !fits(work):
            let parts = arguments.gridOrigin.flatMap { index, origin in
                launch.longestAxis(among: cut).map { axis, count, width in
                    let end = (1..<count).partitioningIndex { length in !fits(.init(work.kind, weight * launch.part(0..<length, along: axis).amount)) }
                    let near = max(end - 1, 1)
                    var next = origin
                    next[axis] += UInt32(near * width)
                    let first = ComputeCommand.dispatch(pipeline, arguments, launch.part(0..<near, along: axis))
                    let rest = ComputeCommand.dispatch(pipeline, arguments.moved(to: next, at: index), launch.part(near..<count, along: axis))
                    return Self(label, first, weight: weight, cut: cut).split(where: fits) + [Self(label, rest, weight: weight, cut: cut)]
                }
            }
            return parts ?? [self]
        default: return [self]
        }
    }

    static func encode(_ passes: [Self], into graph: inout PassGraph, label: String?, measuring heap: (any MTL4CounterHeap)? = nil) throws(RenderingError) {
        let boundary = heap.map { heap in { (graph: inout PassGraph, index: Int) in graph.writeTimestamp(counterHeap: heap, index: index) } }
        let separate = heap != nil && passes.allSatisfy { $0.command != nil }
        let groups = passes.indices.chunked { first, second in passes[first].batches(separatingBlits: separate) && passes[second].batches(separatingBlits: separate) }
        let admitted = separate && groups.count > graph.remainingPasses ? [passes.indices] : groups
        boundary?(&graph, 0)
        try admitted.forEach { group throws(RenderingError) in
            switch passes[group.startIndex].body {
            case .encoded(let encode): try encode(&graph)
            case .command:
                let usages = passes[group].flatMap { pass in pass.command?.usages ?? [] }
                try graph.computePass(label: label ?? passes[group.startIndex].label, usages: usages) { scope, frame throws(RenderingError) in
                    try group.forEach { index throws(RenderingError) in
                        try passes[index].command?.encode(into: &scope, in: &frame)
                        switch heap {
                        case let heap? where index + 1 < group.endIndex:
                            scope.writeTimestamp(counterHeap: heap, index: index + 1, granularity: scope.encoder.stages().contains(.dispatch) ? .precise : .relaxed)
                        default: ()
                        }
                    }
                }
            }
            boundary?(&graph, group.endIndex)
        }
    }
}
