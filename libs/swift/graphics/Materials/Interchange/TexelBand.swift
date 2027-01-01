internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
internal import Encoding
internal import Foundation
internal import Imaging
internal import MaterialsLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

struct TexelBand: Sendable {
    private let uniform: material_texel
    private let groups: [[material_lane]]
    private let rowBytes: Int
    private let width: Int
    private var planes: [(output: MaterialBake.Plane, components: [Int], buffer: any MTLBuffer)] = []

    let height: Int
    let linesAtOnce: Int
    let workers: Int
    let bytes: Int

    init(_ bake: MaterialBake, reading rows: UInt64, within found: MaterialFindings, writing bytes: Int, scratch: Int = 0, overhead: Int = 0, block: Int = 1) throws(RenderingError) {
        let lanes = found.lanes(in: rows)
        let groups = lanes.chunks(ofCount: SIMD4<Float>.scalarCount).map(Array.init)
        let domain = bake.domain
        let (width, height) = lanes.isEmpty && bytes == 0 ? (1, 1) : (domain.width, domain.height)
        let device = try bake.library.requiredDevice
        let extent = device.maximumTexture2DExtent
        try RenderingError.require(lanes.isEmpty || width <= extent, .capacity(width, limit: extent))
        let stride = MemoryLayout<SIMD4<Float>>.stride
        let row = RecordArena.aligned(width * stride, alignment: device.minimumLinearTextureAlignment(for: .rgba32Float))
        let border = found.isPartial && domain.padding > 0 && lanes.contains { lane in lane.property != .coverage } ? domain.padding : nil
        let working = width * bytes
        let processors = ProcessInfo.processInfo.activeProcessorCount
        let available = PixelBudget.memory.bytes
        let room = Int(clamping: found.cost.allowed) - Int(clamping: found.cost.least)
        let reach = height > extent ? 2 * (border ?? 0) : 0
        let capacity = min(height, lanes.isEmpty ? available / max(1, working) : min(extent - reach, device.maxBufferLength / row))
        let minimum = min(height, block)
        try RenderingError.require(minimum <= capacity, .capacity(minimum, limit: max(0, capacity)))
        func demand(_ count: Int) -> (total: Int, padding: Int) {
            let padding =
                border.map { reach in
                    let size = SIMD2(width, min(height, count + 2 * reach))
                    func image(_ format: MTLPixelFormat) -> Int { device.heapTextureSizeAndAlign(descriptor: .plane(format, over: size)).size }
                    func search(_ stride: Int) -> Int { device.heapBufferSizeAndAlign(length: size.x * size.y * stride, options: .storageModePrivate).size }
                    return groups.count * image(.rgba32Float) + image(.r32Float) + search(MemoryLayout<Int16>.stride) + search(MemoryLayout<UInt32>.stride)
                } ?? 0
            let buffers = groups.isEmpty ? 0 : groups.count * max(NSRoundUpToMultipleOfPageSize(count * row), device.heapBufferSizeAndAlign(length: count * row, options: .storageModeShared).size)
            let temporary = block > 1 ? width * min(count, processors * block) : lanes.isEmpty ? 1 : width * count
            return (overhead + buffers + max(working * count + temporary * scratch, padding), padding)
        }
        let limit = min(available, Int(clamping: found.cost.allowed))
        let least = demand(minimum)
        try RenderingError.require(least.total <= limit, .capacity(least.total, limit: limit))
        try RenderingError.require(least.padding <= room, .capacity(least.padding, limit: max(0, room)))
        let target = max(least.total, min(available / processors, limit))
        let fitting = (minimum..<(capacity + 1)).partitioningIndex { count in
            let needed = demand(count)
            return needed.total > target || needed.padding > room
        }
        let count = max(minimum, (fitting - 1) / block * block)
        (self.width, self.height, self.groups, rowBytes, uniform) = (width, height, groups, row, found.measure.least)
        (linesAtOnce, self.bytes, workers) = (count, demand(count).total, lanes.isEmpty ? 1 : min(count, processors))
    }

    mutating func load(_ lines: Range<Int>, from bake: MaterialBake) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        switch planes.first?.output.texture.height {
        case nil where groups.isEmpty: return
        case let height? where height == lines.count: break
        default:
            let descriptor = bake.descriptor(height: lines.count, rows: nil, storage: .shared)
            let device = try bake.library.requiredDevice
            let prior = planes
            planes = try groups.enumerated().map { index, lanes throws(RenderingError) in
                let buffer = try prior.isEmpty ? device.buffer(of: UInt8.self, count: rowBytes * linesAtOnce, options: .storageModeShared) : prior[index].buffer
                let texture = try RenderingError.require(buffer.makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: rowBytes), or: .unavailable(.texture(width: width, height: lines.count)))
                return (MaterialBake.Plane(.each(lanes), into: texture), lanes.map(\.component), buffer)
            }
        }
        try await bake.written(.init(planes: planes.map(\.output), first: .init(x: 0, y: UInt32(lines.lowerBound))))
    }

    func values(of channel: MaterialLibrary.Channel, lines: Int) throws(RenderingError) -> [SIMD4<Float>] {
        try RenderingError.checkCancellation()
        let components = channel.components
        let usual = components.enumerated().reduce(into: SIMD4<Float>.zero) { held, row in held[row.offset] = uniform[row.element] }
        var values = [SIMD4<Float>](repeating: usual, count: lines * width)
        try read(0..<lines, of: components) { index, component, sample in values[index][component - components.lowerBound] = sample }
        return values
    }

    fileprivate func read<Part>(_ lines: Range<Int>, _ body: ([material_texel], Int) -> Part) throws(RenderingError) -> Part {
        try RenderingError.checkCancellation()
        let count = lines.count * width
        var texels = [material_texel](repeating: uniform, count: planes.isEmpty ? 1 : count)
        try read(lines, of: 0..<(Int(material_texel_rows) * SIMD4<Float>.scalarCount)) { index, component, sample in texels[index][component] = sample }
        return body(texels, count)
    }

    private func read(_ lines: Range<Int>, of components: Range<Int>, _ receive: (Int, Int, Float) -> Void) throws(RenderingError) {
        let pitch = rowBytes / MemoryLayout<SIMD4<Float>>.stride
        let sources = planes.lazy.compactMap { plane in
            let selected = plane.components.enumerated().filter { _, component in components.contains(component) }
            return selected.isEmpty ? nil : (plane.buffer, selected)
        }
        try sources.forEach { buffer, selected throws(RenderingError) in
            try RenderingError.checkCancellation()
            try unsafe buffer.withRows(of: SIMD4<Float>.self, offset: lines.lowerBound * rowBytes, count: lines.count * pitch) { samples in
                (0..<lines.count).forEach { row in
                    (0..<width).forEach { column in
                        let sample = samples[row * pitch + column]
                        selected.forEach { lane, component in receive(row * width + column, component, sample[lane]) }
                    }
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension material_texel {
    var isCovered: Bool { coverage > 0 }

    subscript(component: Int) -> Float {
        get { unsafe Span(ofOne: self).bytes.load(fromByteOffset: component * MemoryLayout<Float>.stride, as: Float.self) }
        set {
            var texel = MutableSpan(ofOne: &self)
            var bytes = unsafe texel.mutableBytes
            bytes.storeBytes(of: newValue, toByteOffset: component * MemoryLayout<Float>.stride, as: Float.self)
        }
    }
}

extension material_lane { fileprivate var component: Int { Int(property.rawValue) + Int(lane) } }

extension MaterialLibrary {
    func values(_ property: material_property, of texel: material_texel) -> SIMD4<Float> {
        var value = SIMD4<Float>.zero
        defer { extendLifetime(self) }
        withUnsafePointer(to: texel) { texel in unsafe runtime.texel_value(texel, property, &value) }
        return value
    }
}

extension AsyncSequence where Failure == Never {
    fileprivate func visit<E: Error>(isolation _: isolated (any Actor)? = #isolation, until finished: (Element) async throws(E) -> Bool) async throws(E) {
        for await element in self where try await finished(element) { return }
    }
}

extension MaterialBake {
    func scan<Part: Sendable, State: Sendable>(
        _ rows: UInt64, within found: MaterialFindings, writing bytes: Int = 0, scratch: Int = 0, overhead: Int = 0, reporting report: BakeProgress? = nil,
        starting initial: () throws(RenderingError) -> State, _ read: @escaping @Sendable ([material_texel], Int) -> Part, take: (inout State, [Part]) async throws(RenderingError) -> Bool
    ) async throws(RenderingError) -> State {
        let plan = try TexelBand(self, reading: rows, within: found, writing: bytes, scratch: MemoryLayout<material_texel>.stride + scratch, overhead: overhead)
        return try await PixelBudget.memory.holding(plan.bytes) { () async throws(RenderingError) in
            var state = try initial()
            var band = plan
            try await (0..<plan.height).chunks(ofCount: plan.linesAtOnce).async.visit { lines async throws(RenderingError) in
                try await band.load(lines, from: self)
                let parts = try await (0..<lines.count).evenlyChunked(in: min(plan.workers, lines.count)).concurrentMap { [band] lines throws(RenderingError) in try band.read(lines, read) }
                try RenderingError.checkCancellation()
                let finished = try await take(&state, parts)
                report?(Double(lines.upperBound) / Double(plan.height))
                return finished
            }
            try RenderingError.checkCancellation()
            return state
        }
    }
}
