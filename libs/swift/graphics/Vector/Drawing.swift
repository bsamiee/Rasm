internal import Algorithms
internal import Concurrency
internal import Containers
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
public import ParametersLayout
public import Rendering
public import ShadingLayout
internal import Synchronization
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct VectorNode: Sendable {
    public enum Content: Sendable {
        case shape(VectorShape)
        case group(VectorGroup, [VectorNode])
        case instances(VectorInstances, [VectorNode])
    }

    @Init(label: "_") public var content: Content
    public var transform: packed_float3x2 = .identity
    public var opacity: Float = 1
    public var blendMode: shading_blend_mode = .normal
    public var id: UInt32 = 0
}

extension VectorNode {
    public static func fill(_ path: VectorPath, with paint: VectorPaint, rule: vector_fill_rule = .nonzero, opacity: Float = 1, blendMode: shading_blend_mode = .normal, id: UInt32 = 0) -> Self {
        Self(.shape(VectorShape(path, paint: paint, fillRule: rule)), opacity: opacity, blendMode: blendMode, id: id)
    }

    public static func stroke(
        _ path: VectorPath, with paint: VectorPaint, width: Float, style: VectorStrokeStyle = .standard, opacity: Float = 1, blendMode: shading_blend_mode = .normal, id: UInt32 = 0
    ) -> Self { Self(.shape(VectorShape(path, stroke: VectorStroke(width: width, style: style), paint: paint)), opacity: opacity, blendMode: blendMode, id: id) }
}

@MemberwiseInit(.public) public struct VectorShape: Sendable {
    @Init(label: "_") public var path: VectorPath
    public var stroke: VectorStroke? = nil
    public var paint: VectorPaint
    public var fillRule: vector_fill_rule = .nonzero
    public var paintSpace: vector_paint_space = .path
    public var overprint: UInt32 = 0
}

@MemberwiseInit(.public) public struct VectorGroup: Sendable {
    @MemberwiseInit(.public) public struct Mask: Sendable {
        @Init(label: "_") public var nodes: [VectorNode]
        public var source: vector_mask_source = .opacity
        public var isInverted: Bool = false
        public var curve: [Float] = []
        public var backdrop: SIMD4<Float> = SIMD4(0, 0, 0, 1)
        public var weights: SIMD3<Float> = .zero
    }

    public var clip: VectorPath? = nil
    public var clipRule: vector_fill_rule = .nonzero
    public var mask: Mask? = nil
    public var knockout: vector_knockout = .off
    public var isIsolated: Bool = false
    public var opacityIsShape: Bool = false
}

@MemberwiseInit(.public) public struct VectorInstances: Sendable {
    public var placements: [vector_placement] = []
    public var step: packed_float3x2 = .identity
    public var stepCount: UInt32 = 0
    public var column: SIMD2<Float> = .zero
    public var row: SIMD2<Float> = .zero
    public var rowShift: Float = 0
}

@MemberwiseInit(.public) public struct VectorPattern: Sendable {
    public var figures: [VectorPath]
    public var pattern: vector_pattern
    public var stations: [vector_pattern_station] = []
    public var paint: VectorPaint
    public var stroke: VectorStroke? = nil

    public func drawn(on path: VectorPath) throws(RenderingError) -> VectorNode {
        let marks = try path.marked(with: figures, by: pattern, stations: stations)
        let mode: shading_blend_mode =
            switch pattern.crossing {
            case .higher: pattern.separate == 0 ? .normal : .lighten
            case .sum: .add
            case .top: .normal
            }
        let nodes = marks.map { mark in VectorNode(.shape(VectorShape(mark, stroke: stroke, paint: paint)), blendMode: mode) }
        return VectorNode(.group(VectorGroup(isIsolated: true), nodes))
    }
}

public final class VectorDrawing: Sendable {
    fileprivate enum Block: Sendable {
        case rows([SIMD4<UInt32>])
        case uploaded(any MTLBuffer, [PassResourceUsage])

        func read<Value>(_ body: (Span<SIMD4<UInt32>>) throws(RenderingError) -> Value) throws(RenderingError) -> Value {
            switch self {
            case .rows(let rows): try body(rows.span)
            case .uploaded(let buffer, _): try unsafe buffer.withRows(of: SIMD4<UInt32>.self, body)
            }
        }
    }

    final class Storage: Sendable {
        fileprivate let block: Mutex<Block>
        fileprivate let upload = AsyncLock()
        fileprivate let preparation = Mutex<VectorScene.Preparation?>(nil)
        let images: [any MTLTexture]
        let counts: Mutex<[UInt32]>

        fileprivate init(_ block: [SIMD4<UInt32>], images: [any MTLTexture], after previous: Storage?) {
            self.block = Mutex(.rows(block))
            self.images = images
            counts = Mutex(previous?.counts.withLock { $0 } ?? [])
        }
    }

    public let changed: vector_change
    public let inks: UInt32
    public let process: vector_process

    let storage: Storage
    private let nodes: [(id: UInt32, count: UInt32)]

    public init(
        _ nodes: [VectorNode], encoding: shading_color_encoding = shading_color_encoding(), inks: UInt32 = 0, process: vector_process = .none, after previous: VectorDrawing? = nil
    ) throws(RenderingError) {
        self.inks = inks
        self.process = process
        let rows = try VectorRows(nodes, inks: inks)
        let index = previous?.nodes ?? []
        let same = rows.nodes.elementsEqual(index) { node, entry in node.id == entry.id && node.count == entry.count }
        self.nodes = same ? index : rows.nodes.map { node in (node.id, node.count) }
        let images = rows.images.values.elements
        let prior = previous?.storage.block.withLock { $0 } ?? .rows([])
        (storage, changed) = try prior.read { held throws(RenderingError) in
            let (block, change) = try rows.written(in: encoding, process: process, after: held)
            let matches = change.isEmpty && held.count == block.count && held.indices.allSatisfy { index in held[index] == block[index] }
            return switch previous?.storage {
            case let last? where matches && images.elementsEqual(last.images, by: ===): (last, change)
            case let last: (Storage(block, images: images, after: last), change)
            }
        }
    }

    public var nodeCount: Int { nodes.count }

    public func nodes(identifiedBy id: UInt32) -> Range<Int>? {
        nodes.firstIndex { node in node.id == id }.map { first in
            let end = first + 1 + Int(nodes[first].count)
            return first..<end
        }
    }

    func preparation(for views: [VectorView], memory: UInt64?) -> VectorScene.Preparation {
        let (ready, displaced) = storage.preparation.withLock { held -> (VectorScene.Preparation, VectorScene.Preparation?) in
            switch held {
            case let prior? where prior.memory == memory && (prior.views.isTriviallyIdentical(to: views) || prior.views == views): return (prior, nil)
            default:
                let made = VectorScene.Preparation(views, memory: memory)
                return (made, exchange(&held, with: made))
            }
        }
        extendLifetime(displaced)
        return ready
    }

    func uploaded(on device: any MTLDevice) async throws(RenderingError) -> (any MTLBuffer, [PassResourceUsage]) {
        try await storage.upload.withLock { () async throws(RenderingError) in
            switch storage.block.withLock({ $0 }) {
            case .uploaded(let buffer, let reads) where buffer.device === device: return (buffer, reads)
            case let prior:
                let reads = try storage.images.map { image throws(RenderingError) in
                    try RenderingError.require(image.device === device, .sameDevice)
                    try RenderingError.require(image.textureType == .type2D, .textureType(.type2D))
                    try RenderingError.require(image.allows(.shaderRead), .textureUsage(.shaderRead))
                    try RenderingError.require(image.pixelFormat.layout.sampled == .float, .parameters)
                    return PassResourceUsage(resource: image, access: .read(stages: .dispatch))
                }
                let made = try prior.read { rows throws(RenderingError) in try device.buffer(copying: rows, label: "VectorDrawing") }
                try RenderingError.checkCancellation()
                extendLifetime(storage.block.withLock { exchange(&$0, with: .uploaded(made, reads)) })
                return (made, reads)
            }
        }
    }
}

struct VectorRows {
    private enum Step {
        case siblings(ArraySlice<VectorNode>)
        case descendants(of: Int)
        case mask(group: Int, from: Int)
    }

    private(set) var paths: OrderedSet<VectorPath> = []
    private(set) var nodes: [vector_node] = []
    fileprivate private(set) var images: OrderedDictionary<ObjectIdentifier, any MTLTexture> = [:]
    private var shapes: [vector_shape] = []
    private var groups: [vector_group] = []
    private var instances: [vector_instances] = []
    private var placements: [vector_placement] = []
    private var strokes: [VectorStroke] = []
    private var paints: [vector_paint] = []
    private var stops: [vector_stop] = []
    private var meshPoints: [vector_mesh_point] = []
    private var sites: [vector_color_site] = []
    private var levels: [Float] = []

    private let inks: UInt32
    private let extraRows: Int

    init(_ nodes: [VectorNode], inks: UInt32 = 0) throws(RenderingError) {
        self.inks = inks
        try RenderingError.require(inks <= vector_drawing.ink_limit, .capacity(Int(inks), limit: Int(vector_drawing.ink_limit)))
        extraRows = max(Int(inks) - 1, 0) / 3
        self.nodes.reserveCapacity(nodes.count)
        var steps: [Step] = [.siblings(nodes[...])]
        while let step = steps.popLast() {
            let place = self.nodes.count
            switch step {
            case .descendants(let parent): self.nodes[parent].count = try UInt32(rows: place - parent - 1)
            case .mask(let group, let start): groups[group].mask_count = try UInt32(rows: place - start)
            case .siblings(let rows) where !rows.isEmpty:
                let node = rows[rows.startIndex]
                steps.append(.siblings(rows.dropFirst()))
                let kind: vector_node_kind
                let item: UInt32
                switch node.content {
                case .shape(let shape): (kind, item) = (.shape, try append(shape))
                case .instances(let copies, let children):
                    (kind, item) = (.instances, try append(copies))
                    steps.append(.descendants(of: place))
                    steps.append(.siblings(children[...]))
                case .group(let group, let children):
                    (kind, item) = (.group, try append(group))
                    steps.append(.descendants(of: place))
                    steps.append(.siblings(children[...]))
                    switch group.mask {
                    case nil: break
                    case let mask?:
                        steps.append(.mask(group: Int(item), from: place + 1))
                        steps.append(.siblings(mask.nodes[...]))
                    }
                }
                let row = vector_node(transform: node.transform, opacity: node.opacity, kind: kind, blend_mode: node.blendMode, item: item, count: 0, id: node.id)
                _ = try Self.push(row, onto: &self.nodes)
            case .siblings: break
            }
        }
    }

    func written(in encoding: shading_color_encoding, process: vector_process, after previous: Span<SIMD4<UInt32>>) throws(RenderingError) -> (block: [SIMD4<UInt32>], changed: vector_change) {
        let (pens, dashes, stations) = try VectorStroke.columns(of: strokes)
        @unsafe func draw(
            _ paths: vector_paths, _ node: UnsafePointer<vector_node>, _ shape: UnsafePointer<vector_shape>, _ group: UnsafePointer<vector_group>, _ copies: UnsafePointer<vector_instances>,
            _ placement: UnsafePointer<vector_placement>, _ stroke: UnsafePointer<vector_stroke>, _ dash: UnsafePointer<Float>, _ station: UnsafePointer<vector_station>,
            _ paint: UnsafePointer<vector_paint>, _ stop: UnsafePointer<vector_stop>, _ point: UnsafePointer<vector_mesh_point>, _ site: UnsafePointer<vector_color_site>, _ level: UnsafePointer<Float>
        ) throws(RenderingError) -> ([SIMD4<UInt32>], vector_change) {
            var drawing = unsafe vector_drawing(
                paths: paths, nodes: node, node_count: nodes.count, shapes: shape, shape_count: shapes.count, groups: group, group_count: groups.count, instances: copies,
                instances_count: instances.count, placements: placement, placement_count: placements.count, strokes: stroke, stroke_count: pens.count, dashes: dash, dash_count: dashes.count,
                stations: station, station_count: stations.count, paints: paint, paint_count: paints.count, stops: stop, stop_count: stops.count, mesh_points: point,
                mesh_point_count: meshPoints.count, sites: site, site_count: sites.count, levels: level, level_count: levels.count, images: nil, image_count: 0, encoding: encoding, inks: inks,
                process: process)
            return try unsafe Self.write(&drawing, after: previous)
        }
        return try RecordArena.with { arena throws(RenderingError) in
            try unsafe VectorPath.withPaths(paths.elements, by: arena) { paths throws(RenderingError) in
                try unsafe draw(paths, nodes, shapes, groups, instances, placements, pens, dashes, stations, paints, stops, meshPoints, sites, levels)
            }
        }
    }

    @unsafe private static func write(_ drawing: UnsafePointer<vector_drawing>, after previous: Span<SIMD4<UInt32>>) throws(RenderingError) -> (block: [SIMD4<UInt32>], changed: vector_change) {
        let stride = MemoryLayout<SIMD4<UInt32>>.stride
        var changed = vector_change()
        var needed = previous.count
        func fill(_ capacity: Int) throws(RenderingError) -> [SIMD4<UInt32>] {
            try unsafe Array(unsafeUninitializedCapacity: capacity) { block, count throws(RenderingError) in
                let room = UnsafeMutableRawBufferPointer(block)
                let bytes = try unsafe RenderingError.written { refusal in
                    previous.withUnsafeBytes { held in unsafe vector_drawing_write(drawing, held.isEmpty ? nil : held.baseAddress, &changed, room.isEmpty ? nil : room.baseAddress, room.count, refusal)
                    }
                }
                try RenderingError.require(bytes > 0 && bytes.isMultiple(of: stride), .unavailable(.plan))
                needed = bytes / stride
                count = needed <= capacity ? needed : 0
            }
        }
        let first = try fill(needed)
        let block = try first.isEmpty ? fill(needed) : first
        try RenderingError.require(!block.isEmpty, .unavailable(.plan))
        return (block, changed)
    }

    private static func push<Row>(_ row: Row, onto rows: inout [Row]) throws(RenderingError) -> UInt32 {
        let index = try UInt32(rows: rows.count, adding: 1)
        rows.append(row)
        return index
    }

    private static func push<Row>(_ batch: [Row], onto rows: inout [Row]) throws(RenderingError) -> (first: UInt32, count: UInt32) {
        let first = try UInt32(rows: rows.count, adding: batch.count)
        rows.append(contentsOf: batch)
        return (first, UInt32(batch.count))
    }

    private mutating func append(_ shape: VectorShape) throws(RenderingError) -> UInt32 {
        let later = shape.paint.laterInks
        let fits = later.count <= extraRows && later.allSatisfy(\.laterInks.isEmpty)
        try RenderingError.require(fits, .unfit, at: "shapes.paint[\(shapes.count)]", stating: "\(inks) inks take at most \(extraRows) later paints, none with paints of its own")
        let stroke = try shape.stroke.map { stroke throws(RenderingError) in try Self.push(stroke, onto: &strokes) } ?? UInt32(vector_shape.absent_index)
        let record = vector_shape(
            path: try append(shape.path), stroke: stroke, paint: try UInt32(rows: paints.count, adding: 1 + extraRows), overprint: shape.overprint, fill_rule: shape.fillRule,
            paint_space: shape.paintSpace)
        try chain(CollectionOfOne(shape.paint), later).forEach { plate throws(RenderingError) in try append(plate) }
        let blank = paints[paints.count - 1].with { row in row.tint = SIMD4(0, 0, 0, row.tint.w) }
        paints += repeatElement(blank, count: extraRows - later.count)
        return try Self.push(record, onto: &shapes)
    }

    private mutating func append(_ paint: VectorPaint) throws(RenderingError) {
        var record = vector_paint()
        (record.frame, record.tint, record.sweep) = (paint.frame, paint.tint, 1)
        func ramp(_ gradient: VectorPaint.Gradient, _ kind: vector_paint_kind) throws(RenderingError) {
            (record.first, record.count) = try Self.push(gradient.stops, onto: &stops)
            (record.kind, record.across, record.mixing, record.smoothness) = (kind, gradient.across, gradient.mixing, gradient.smoothness)
        }
        switch paint.style {
        case .solid: record.kind = .solid
        case .linear(let gradient): try ramp(gradient, .linear)
        case .radial(let gradient, let focalPoint, let focalRadius):
            try ramp(gradient, .radial)
            (record.focal_point, record.focal_radius) = (focalPoint, focalRadius)
        case .conic(let gradient, let sweep):
            try ramp(gradient, .conic)
            record.sweep = sweep
        case .mesh(let points, let columns, let smoothness, let mixing):
            (record.first, record.count) = try Self.push(points, onto: &meshPoints)
            (record.kind, record.columns, record.smoothness, record.mixing) = (.mesh, try UInt16(rows: columns), smoothness, mixing)
        case .freeform(let colors, let mixing):
            (record.first, record.count) = try Self.push(colors, onto: &sites)
            (record.kind, record.mixing) = (.freeform, mixing)
        case .image(let texture, let across, let down):
            images[ObjectIdentifier(texture)] = texture
            (record.kind, record.across, record.down) = (.image, across, down)
            record.image.handle = texture.gpuResourceID.handle
        }
        paints.append(record)
    }

    private mutating func append(_ group: VectorGroup) throws(RenderingError) -> UInt32 {
        let mask = group.mask ?? VectorGroup.Mask([])
        let clip = try group.clip.map { clip throws(RenderingError) in try append(clip) } ?? UInt32(vector_shape.absent_index)
        let curve = try Self.push(mask.curve, onto: &levels)
        let record = vector_group(
            clip: clip, clip_rule: group.clipRule, knockout: group.knockout, isolated: group.isIsolated ? 1 : 0, opacity_is_shape: group.opacityIsShape ? 1 : 0, mask_source: mask.source,
            mask_inverted: mask.isInverted ? 1 : 0, mask_count: 0, first_level: curve.first, level_count: curve.count, mask_backdrop: mask.backdrop, mask_weights: packed_float3(mask.weights))
        return try Self.push(record, onto: &groups)
    }

    private mutating func append(_ copies: VectorInstances) throws(RenderingError) -> UInt32 {
        let run = try Self.push(copies.placements, onto: &placements)
        let record = vector_instances(
            first_placement: run.first, placement_count: run.count, step: copies.step, step_count: copies.stepCount, column: copies.column, row: copies.row, row_shift: copies.rowShift)
        return try Self.push(record, onto: &instances)
    }

    private mutating func append(_ path: VectorPath) throws(RenderingError) -> UInt32 { try UInt32(rows: paths.append(path).index, adding: 1) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension vector_change {
    public static let empty = Self(bounds: SIMD4(.infinity, .infinity, -.infinity, -.infinity), margin: 0, viewport_margin: 0)

    public var isEmpty: Bool { bounds.x > bounds.z || bounds.y > bounds.w }

    public func union(_ other: Self) -> Self {
        let corners = SIMD4(lowHalf: pointwiseMin(bounds.lowHalf, other.bounds.lowHalf), highHalf: pointwiseMax(bounds.highHalf, other.bounds.highHalf))
        let joined = Self(bounds: corners, margin: max(margin, other.margin), viewport_margin: max(viewport_margin, other.viewport_margin))
        return isEmpty ? (other.isEmpty ? .empty : other) : (other.isEmpty ? self : joined)
    }
}
