internal import Algorithms
internal import Containers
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

extension VectorNode {
    public static func fill(_ path: VectorPath, with paint: VectorPaint, rule: vector_fill_rule = .nonzero, opacity: Float = 1, blendMode: shading_blend_mode = .normal, id: UInt32 = 0) -> Self {
        Self(.shape(VectorShape(path, paint: paint, fillRule: rule)), opacity: opacity, blendMode: blendMode, id: id)
    }

    public static func stroke(
        _ path: VectorPath, with paint: VectorPaint, width: Float, style: VectorStrokeStyle = .standard, opacity: Float = 1, blendMode: shading_blend_mode = .normal, id: UInt32 = 0
    ) -> Self { Self(.shape(VectorShape(path, stroke: VectorStroke(width: width, style: style), paint: paint)), opacity: opacity, blendMode: blendMode, id: id) }
}

public final class VectorDrawing: Sendable {
    public let changed: vector_change
    public let inks: UInt32
    public let process: vector_process
    let block: [SIMD4<UInt32>]
    let images: [any MTLTexture]
    let counts: Mutex<[UInt32]>
    private let nodes: [vector_node]
    private let uploads = Mutex(BoundedCache<ObjectIdentifier, any MTLBuffer>())

    public var nodeCount: Int { nodes.count }

    public init(
        _ nodes: [VectorNode], encoding: shading_color_encoding = shading_color_encoding(), inks: UInt32 = 0, process: vector_process = .none, after previous: VectorDrawing? = nil
    ) throws(RenderingError) {
        self.inks = inks
        self.process = process
        let rows = try VectorRows(nodes, inks: inks)
        self.nodes = rows.nodes
        images = rows.images.uniqued(on: ObjectIdentifier.init)
        counts = Mutex(previous?.counts.withLock { counts in counts } ?? [])
        (block, changed) = try rows.written(in: encoding, process: process, after: previous?.block ?? [])
    }

    func buffer(on device: any MTLDevice) throws(RenderingError) -> any MTLBuffer {
        try uploads.value(forKey: ObjectIdentifier(device)) { () throws(RenderingError) in try device.buffer(copying: block.span, label: "VectorDrawing") }
    }

    public func nodes(identifiedBy id: UInt32) -> Range<Int>? {
        nodes.firstIndex { node in node.id == id }.map { first in
            let end = first + 1 + Int(nodes[first].count)
            return first..<end
        }
    }
}

// --- [ROWS]

struct VectorRows {
    private enum Step {
        case node(VectorNode)
        case counted(WritableKeyPath<VectorRows, UInt32>, from: Int)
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
    private(set) var images: [any MTLTexture] = []
    private var known: [VectorPath: UInt32] = [:]

    private let inks: UInt32
    private let extraRows: Int

    init(_ nodes: [VectorNode], inks: UInt32 = 0) throws(RenderingError) {
        self.inks = inks
        extraRows = max(Int(min(inks, UInt32(vector_drawing.ink_limit))) - 1, 0) / 3
        var steps = nodes.reversed().map(Step.node)
        while let step = steps.popLast() { steps.append(contentsOf: try taken(step).reversed()) }
    }

    private static func push<Row>(_ row: Row, onto rows: inout [Row]) -> UInt32 {
        rows.append(row)
        return UInt32(clamping: rows.count - 1)
    }

    private mutating func taken(_ step: Step) throws(RenderingError) -> [Step] {
        let place = nodes.count
        switch step {
        case .counted(let count, let first):
            self[keyPath: count] = UInt32(clamping: place - first)
            return []
        case .node(let node):
            let (kind, item, masks, inside): (vector_node_kind, UInt32, [VectorNode], [VectorNode]) =
                switch node.content {
                case .shape(let shape): (.shape, try append(shape), [], [])
                case .group(let group, let nodes): (.group, append(group), group.mask?.nodes ?? [], nodes)
                case .instances(let copies, let nodes): (.instances, append(copies), [], nodes)
                }
            nodes.append(vector_node(transform: node.transform, opacity: node.opacity, kind: kind, blend_mode: node.blendMode, item: item, count: 0, id: node.id))
            let masked: [Step] = masks.isEmpty ? [] : [.counted(\.groups[groups.count - 1].mask_count, from: place + 1)]
            let steps: [[Step]] = [masks.map(Step.node), masked, inside.map(Step.node), [.counted(\.nodes[place].count, from: place + 1)]]
            return steps.flatMap(\.self)
        }
    }

    private mutating func append(_ shape: VectorShape) throws(RenderingError) -> UInt32 {
        let later = shape.paint.laterInks
        let plates: [VectorPaint] = [shape.paint] + later
        let fits = later.count <= extraRows && later.allSatisfy(\.laterInks.isEmpty)
        try RenderingError.require(fits, .unfit, at: "shapes.paint[\(shapes.count)]", stating: "\(inks) inks take at most \(extraRows) later paints, none with paints of its own")
        let rows = plates.map { plate in plate.record(into: &tables) }
        let blank = rows[rows.count - 1].with { row in row.tint = SIMD4(0, 0, 0, row.tint.w) }
        let stroke = shape.stroke.map { stroke in Self.push(stroke, onto: &strokes) } ?? UInt32(vector_shape.absent_index)
        let record = vector_shape(path: append(shape.path), stroke: stroke, paint: UInt32(clamping: paints.count), overprint: shape.overprint, fill_rule: shape.fillRule, paint_space: shape.paintSpace)
        images += plates.compactMap(\.image)
        paints += rows
        paints += repeatElement(blank, count: extraRows - later.count)
        return Self.push(record, onto: &shapes)
    }

    private mutating func append(_ group: VectorGroup) -> UInt32 {
        let mask = group.mask ?? VectorGroup.Mask([])
        let clip = group.clip.map { clip in append(clip) } ?? UInt32(vector_shape.absent_index)
        let record = vector_group(
            clip: clip, clip_rule: group.clipRule, knockout: group.knockout, isolated: group.isIsolated ? 1 : 0, opacity_is_shape: group.opacityIsShape ? 1 : 0, mask_source: mask.source,
            mask_inverted: mask.isInverted ? 1 : 0, mask_count: 0, first_level: UInt32(clamping: levels.count), level_count: UInt32(clamping: mask.curve.count), mask_backdrop: mask.backdrop,
            mask_weights: packed_float3(mask.weights))
        levels += mask.curve
        return Self.push(record, onto: &groups)
    }

    private mutating func append(_ copies: VectorInstances) -> UInt32 {
        let record = vector_instances(
            first_placement: UInt32(clamping: placements.count), placement_count: UInt32(clamping: copies.placements.count), step: copies.step, step_count: copies.stepCount, column: copies.column,
            row: copies.row, row_shift: copies.rowShift)
        placements += copies.placements
        return Self.push(record, onto: &instances)
    }

    private mutating func append(_ path: VectorPath) -> UInt32 {
        let place = known[path] ?? Self.push(path, onto: &paths)
        known[path] = place
        return place
    }

    // --- [BLOCK]

    func written(in encoding: shading_color_encoding, process: vector_process, after previous: [SIMD4<UInt32>]) throws(RenderingError) -> (block: [SIMD4<UInt32>], changed: vector_change) {
        try RecordArena.with { arena throws(RenderingError) in
            let (pens, dashes, stations) = VectorStroke.columns(of: strokes)
            let drawing = unsafe arena.value(
                vector_drawing(
                    paths: VectorPath.lent(paths, by: arena), nodes: arena.buffer(nodes), node_count: nodes.count, shapes: arena.buffer(shapes), shape_count: shapes.count,
                    groups: arena.buffer(groups), group_count: groups.count, instances: arena.buffer(instances), instances_count: instances.count, placements: arena.buffer(placements),
                    placement_count: placements.count, strokes: arena.buffer(pens), stroke_count: pens.count, dashes: arena.buffer(dashes), dash_count: dashes.count, stations: arena.buffer(stations),
                    station_count: stations.count, paints: arena.buffer(paints), paint_count: paints.count, stops: arena.buffer(tables.stops), stop_count: tables.stops.count,
                    mesh_points: arena.buffer(tables.meshPoints), mesh_point_count: tables.meshPoints.count, sites: arena.buffer(tables.sites), site_count: tables.sites.count,
                    levels: arena.buffer(levels), level_count: levels.count, images: nil, image_count: 0, encoding: encoding, inks: inks, process: process))
            var changed = vector_change()
            func filled(_ count: Int) throws(RenderingError) -> [SIMD4<UInt32>] {
                var block = [SIMD4<UInt32>](repeating: .zero, count: count)
                let bytes = try unsafe RenderingError.written { refusal in
                    block.withUnsafeMutableBytes { room in
                        previous.withUnsafeBytes { held in unsafe vector_drawing_write(drawing, held.isEmpty ? nil : held.baseAddress, &changed, room.baseAddress, room.count, refusal) }
                    }
                }
                let needed = RecordArena.aligned(bytes) / MemoryLayout<SIMD4<UInt32>>.stride
                block.removeLast(max(count - needed, 0))
                return try needed > count ? filled(needed) : block
            }
            return (block: try filled(previous.count), changed: changed)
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
        return isEmpty ? other : other.isEmpty ? self : joined
    }
}
