internal import Algorithms
internal import Containers
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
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
    final class Counts: Sendable {
        let words: [UInt32]

        init(_ words: [UInt32]) { self.words = words }
    }

    public let changed: vector_change
    public let inks: UInt32
    public let process: vector_process

    let block: [SIMD4<UInt32>]
    let images: [any MTLTexture]
    let counts: Mutex<Counts?>

    private let nodes: [vector_node]
    private let upload = Mutex<Pass.Plan.Resource?>(nil)

    public init(
        _ nodes: [VectorNode], encoding: shading_color_encoding = shading_color_encoding(), inks: UInt32 = 0, process: vector_process = .none, after previous: VectorDrawing? = nil
    ) throws(RenderingError) {
        self.inks = inks
        self.process = process
        let rows = try VectorRows(nodes, inks: inks)
        self.nodes = rows.nodes
        images = rows.tables.images.uniqued(on: ObjectIdentifier.init)
        counts = Mutex(previous?.counts.withLock { counts in counts })
        (block, changed) = try rows.written(in: encoding, process: process, after: previous?.block ?? [])
    }

    public var nodeCount: Int { nodes.count }

    public func nodes(identifiedBy id: UInt32) -> Range<Int>? {
        nodes.firstIndex { node in node.id == id }.map { first in
            let end = first + 1 + Int(nodes[first].count)
            return first..<end
        }
    }

    func resource(on device: any MTLDevice) throws(RenderingError) -> Pass.Plan.Resource {
        let prior = upload.withLock(\.self)
        switch prior {
        case let ready? where ready.buffer?.device === device: return ready
        default: break
        }
        let reads = try images.map { image throws(RenderingError) in
            try RenderingError.require(image.device === device, .sameDevice)
            try RenderingError.require(image.textureType == .type2D, .textureType(.type2D))
            try RenderingError.require(image.allows(.shaderRead), .textureUsage(.shaderRead))
            return PassResourceUsage(resource: image, access: .read(stages: .dispatch))
        }
        let made = Pass.Plan.Resource.buffer(try device.buffer(copying: block.span, label: "VectorDrawing"), accesses: reads)
        defer { extendLifetime((prior, made)) }
        return upload.withLock { held in
            switch held {
            case let ready? where ready.buffer?.device === device: return ready
            default:
                held = held?.buffer === prior?.buffer ? made : held
                return made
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

    private(set) var paths: [VectorPath] = []
    private(set) var nodes: [vector_node] = []
    private(set) var shapes: [vector_shape] = []
    private(set) var groups: [vector_group] = []
    private(set) var instances: [vector_instances] = []
    private(set) var placements: [vector_placement] = []
    private(set) var strokes: [VectorStroke] = []
    private(set) var paints: [vector_paint] = []
    private(set) var tables = VectorPaintTables()
    private(set) var levels: [Float] = []

    private var known: [VectorPath: UInt32] = [:]

    private let inks: UInt32
    private let extraRows: Int

    init(_ nodes: [VectorNode], inks: UInt32 = 0) throws(RenderingError) {
        self.inks = inks
        try RenderingError.require(inks <= vector_drawing.ink_limit, .capacity(Int(inks), limit: Int(vector_drawing.ink_limit)))
        extraRows = max(Int(inks) - 1, 0) / 3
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

    func written(in encoding: shading_color_encoding, process: vector_process, after previous: [SIMD4<UInt32>]) throws(RenderingError) -> (block: [SIMD4<UInt32>], changed: vector_change) {
        try RecordArena.with { arena throws(RenderingError) in
            let (pens, dashes, stations) = try VectorStroke.columns(of: strokes)
            let paths = try unsafe VectorPath.lent(paths, by: arena)
            let drawing = unsafe arena.value(
                vector_drawing(
                    paths: paths, nodes: arena.buffer(nodes), node_count: nodes.count, shapes: arena.buffer(shapes), shape_count: shapes.count, groups: arena.buffer(groups), group_count: groups.count,
                    instances: arena.buffer(instances), instances_count: instances.count, placements: arena.buffer(placements), placement_count: placements.count, strokes: arena.buffer(pens),
                    stroke_count: pens.count, dashes: arena.buffer(dashes), dash_count: dashes.count, stations: arena.buffer(stations), station_count: stations.count, paints: arena.buffer(paints),
                    paint_count: paints.count, stops: arena.buffer(tables.stops), stop_count: tables.stops.count, mesh_points: arena.buffer(tables.meshPoints),
                    mesh_point_count: tables.meshPoints.count, sites: arena.buffer(tables.sites), site_count: tables.sites.count, levels: arena.buffer(levels), level_count: levels.count, images: nil,
                    image_count: 0, encoding: encoding, inks: inks, process: process))
            var changed = vector_change()
            let stride = MemoryLayout<SIMD4<UInt32>>.stride
            func fill(_ capacity: Int) throws(RenderingError) -> (block: [SIMD4<UInt32>], needed: Int) {
                var block = [SIMD4<UInt32>](repeating: .zero, count: capacity)
                let bytes = try unsafe RenderingError.written { refusal in
                    block.withUnsafeMutableBytes { room in
                        previous.withUnsafeBytes { held in
                            unsafe vector_drawing_write(drawing, held.isEmpty ? nil : held.baseAddress, &changed, room.isEmpty ? nil : room.baseAddress, room.count, refusal)
                        }
                    }
                }
                let (rows, tail) = bytes.quotientAndRemainder(dividingBy: stride)
                let needed = rows + (tail == 0 ? 0 : 1)
                try RenderingError.require(needed > 0 && needed <= Int.max / stride, .parameters)
                return (needed > capacity ? [] : needed == capacity ? block : Array(block.prefix(needed)), needed)
            }
            let first = try fill(previous.count)
            let final = try first.block.isEmpty ? fill(first.needed) : first
            try RenderingError.require(final.block.count == final.needed, .unavailable(.plan))
            return (block: final.block, changed: changed)
        }
    }

    private static func push<Row>(_ row: Row, onto rows: inout [Row]) throws(RenderingError) -> UInt32 {
        let index = try UInt32(rows: rows.count, adding: 1)
        rows.append(row)
        return index
    }

    private mutating func append(_ shape: VectorShape) throws(RenderingError) -> UInt32 {
        let later = shape.paint.laterInks
        let fits = later.count <= extraRows && later.allSatisfy(\.laterInks.isEmpty)
        try RenderingError.require(fits, .unfit, at: "shapes.paint[\(shapes.count)]", stating: "\(inks) inks take at most \(extraRows) later paints, none with paints of its own")
        let stroke = try shape.stroke.map { stroke throws(RenderingError) in try Self.push(stroke, onto: &strokes) } ?? UInt32(vector_shape.absent_index)
        let record = vector_shape(
            path: try append(shape.path), stroke: stroke, paint: try UInt32(rows: paints.count, adding: 1 + extraRows), overprint: shape.overprint, fill_rule: shape.fillRule,
            paint_space: shape.paintSpace)
        try chain(CollectionOfOne(shape.paint), later).forEach { plate throws(RenderingError) in paints.append(try plate.record(into: &tables)) }
        let blank = paints[paints.count - 1].with { row in row.tint = SIMD4(0, 0, 0, row.tint.w) }
        paints += repeatElement(blank, count: extraRows - later.count)
        return try Self.push(record, onto: &shapes)
    }

    private mutating func append(_ group: VectorGroup) throws(RenderingError) -> UInt32 {
        let mask = group.mask ?? VectorGroup.Mask([])
        let clip = try group.clip.map { clip throws(RenderingError) in try append(clip) } ?? UInt32(vector_shape.absent_index)
        let record = vector_group(
            clip: clip, clip_rule: group.clipRule, knockout: group.knockout, isolated: group.isIsolated ? 1 : 0, opacity_is_shape: group.opacityIsShape ? 1 : 0, mask_source: mask.source,
            mask_inverted: mask.isInverted ? 1 : 0, mask_count: 0, first_level: try UInt32(rows: levels.count, adding: mask.curve.count), level_count: UInt32(mask.curve.count),
            mask_backdrop: mask.backdrop, mask_weights: packed_float3(mask.weights))
        levels += mask.curve
        return try Self.push(record, onto: &groups)
    }

    private mutating func append(_ copies: VectorInstances) throws(RenderingError) -> UInt32 {
        let record = vector_instances(
            first_placement: try UInt32(rows: placements.count, adding: copies.placements.count), placement_count: UInt32(copies.placements.count), step: copies.step, step_count: copies.stepCount,
            column: copies.column, row: copies.row, row_shift: copies.rowShift)
        placements += copies.placements
        return try Self.push(record, onto: &instances)
    }

    private mutating func append(_ path: VectorPath) throws(RenderingError) -> UInt32 {
        switch known[path] {
        case let index?: return index
        case nil:
            let index = try Self.push(path, onto: &paths)
            known[path] = index
            return index
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension vector_change {
    public static let empty = Self(bounds: SIMD4(.infinity, .infinity, -.infinity, -.infinity), margin: 0, viewport_margin: 0)

    public var isEmpty: Bool { bounds.x > bounds.z || bounds.y > bounds.w }

    public func union(_ other: Self) -> Self {
        let corners = SIMD4(lowHalf: pointwiseMin(bounds.lowHalf, other.bounds.lowHalf), highHalf: pointwiseMax(bounds.highHalf, other.bounds.highHalf))
        let joined = Self(bounds: corners, margin: max(margin, other.margin), viewport_margin: max(viewport_margin, other.viewport_margin))
        return switch (isEmpty, other.isEmpty) {
        case (true, true): .empty
        case (true, false): other
        case (false, true): self
        case (false, false): joined
        }
    }
}
