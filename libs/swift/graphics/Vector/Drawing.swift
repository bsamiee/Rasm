internal import Algorithms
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
    public var transform: packed_float3x2 = .unplaced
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
    public var step: packed_float3x2 = .unplaced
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
    private let uploaded = Mutex<(any MTLBuffer)?>(nil)

    public var nodeCount: Int { nodes.count }

    public init(
        _ nodes: [VectorNode], encoding: shading_color_encoding = shading_color_encoding(), inks: UInt32 = 0, process: vector_process = .none, after previous: VectorDrawing? = nil
    ) throws(RenderingError) {
        self.inks = inks
        self.process = process
        let rows = nodes.reduce(into: VectorRows(inks: inks)) { rows, node in rows.append(node) }
        self.nodes = rows.nodes
        images = Array(rows.images.uniqued(on: ObjectIdentifier.init))
        counts = Mutex(previous?.counts.withLock { counts in counts } ?? [])
        (block, changed) = try rows.written(in: encoding, process: process, after: previous?.block ?? [])
    }

    func buffer(on device: any MTLDevice) throws(RenderingError) -> any MTLBuffer {
        try uploaded.withLock { held throws(RenderingError) in
            switch held {
            case let buffer? where buffer.device === device: return buffer
            default:
                let buffer = try device.buffer(copying: block.span, label: "VectorDrawing")
                held = buffer
                return buffer
            }
        }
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
    private(set) var paths: [vector_path] = []
    private(set) var verbs: [vector_verb] = []
    private(set) var points: [SIMD2<Float>] = []
    private(set) var weights: [Float] = []
    private(set) var nodes: [vector_node] = []
    private(set) var shapes: [vector_shape] = []
    private(set) var groups: [vector_group] = []
    private(set) var instances: [vector_instances] = []
    private(set) var placements: [vector_placement] = []
    private(set) var strokes: [vector_stroke] = []
    private(set) var dashes: [Float] = []
    private(set) var stations: [vector_station] = []
    private(set) var paints: [vector_paint] = []
    private(set) var tables = VectorPaintTables()
    private(set) var levels: [Float] = []
    private(set) var images: [any MTLTexture] = []
    private var known: [VectorPath: UInt32] = [:]

    private let inks: UInt32
    private let extraRows: Int

    init(inks: UInt32 = 0) {
        self.inks = inks
        extraRows = max(Int(min(inks, UInt32(vector_drawing.ink_limit))) - 1, 0) / 3
    }

    private static func push<Row>(_ row: Row, onto rows: inout [Row]) -> UInt32 {
        rows.append(row)
        return UInt32(rows.count - 1)
    }

    mutating func append(_ node: VectorNode) {
        let place = nodes.count
        nodes.append(vector_node())
        let (kind, item): (vector_node_kind, UInt32) =
            switch node.content {
            case .shape(let shape): (.shape, append(shape))
            case .group(let group, let inside): (.group, append(group, around: inside))
            case .instances(let copies, let inside): (.instances, append(copies, of: inside))
            }
        nodes[place] = vector_node(transform: node.transform, opacity: node.opacity, kind: kind, blend_mode: node.blendMode, item: item, count: UInt32(nodes.count - place - 1), id: node.id)
    }

    private mutating func append(_ shape: VectorShape) -> UInt32 {
        let later = shape.paint.laterInks.prefix(extraRows)
        images += chain(CollectionOfOne(shape.paint), later).compactMap(\.image)
        let first = shape.paint.record(into: &tables)
        let paint = Self.push(first, onto: &paints)
        let supplied = later.map { row in row.record(into: &tables) }
        var blank = supplied.last ?? first
        blank.tint = SIMD4(0, 0, 0, blank.tint.w)
        paints += supplied
        paints += repeatElement(blank, count: extraRows - supplied.count)
        let stroke = shape.stroke.map { stroke in append(stroke) } ?? UInt32(vector_shape.absent_index)
        let path = append(shape.path)
        return Self.push(vector_shape(path: path, stroke: stroke, paint: paint, overprint: shape.overprint, fill_rule: shape.fillRule, paint_space: shape.paintSpace), onto: &shapes)
    }

    private mutating func append(_ group: VectorGroup, around inside: [VectorNode]) -> UInt32 {
        let mask = group.mask ?? VectorGroup.Mask([])
        let first = nodes.count
        mask.nodes.forEach { node in append(node) }
        let masking = UInt32(nodes.count - first)
        inside.forEach { node in append(node) }
        var record = vector_group()
        record.clip = group.clip.map { clip in append(clip) } ?? UInt32(vector_shape.absent_index)
        (record.clip_rule, record.knockout) = (group.clipRule, group.knockout)
        (record.isolated, record.opacity_is_shape) = (group.isIsolated ? 1 : 0, group.opacityIsShape ? 1 : 0)
        (record.mask_source, record.mask_count, record.mask_backdrop) = (mask.source, masking, mask.backdrop)
        (record.mask_inverted, record.mask_weights) = (mask.isInverted ? 1 : 0, packed_float3(mask.weights))
        (record.first_level, record.level_count) = (UInt32(levels.count), UInt32(mask.curve.count))
        levels += mask.curve
        return Self.push(record, onto: &groups)
    }

    private mutating func append(_ copies: VectorInstances, of inside: [VectorNode]) -> UInt32 {
        inside.forEach { node in append(node) }
        let record = vector_instances(
            first_placement: UInt32(placements.count), placement_count: UInt32(copies.placements.count), step: copies.step, step_count: copies.stepCount, column: copies.column, row: copies.row,
            row_shift: copies.rowShift)
        placements += copies.placements
        return Self.push(record, onto: &instances)
    }

    private mutating func append(_ stroke: VectorStroke) -> UInt32 {
        let record = stroke.style.record(width: stroke.width, firstDash: dashes.count, firstStation: stations.count)
        dashes += stroke.style.dashes
        stations += stroke.style.profile
        return Self.push(record, onto: &strokes)
    }

    private mutating func append(_ path: VectorPath) -> UInt32 {
        switch known[path] {
        case let place?: return place
        case nil:
            let place = Self.push(path.record, onto: &paths)
            verbs += path.verbs
            points += path.points
            weights += path.weights
            known[path] = place
            return place
        }
    }

    // --- [BLOCK]

    func written(in encoding: shading_color_encoding, process: vector_process, after previous: [SIMD4<UInt32>]) throws(RenderingError) -> (block: [SIMD4<UInt32>], changed: vector_change) {
        try RecordArena.with { arena throws(RenderingError) in
            let outlines = unsafe vector_paths(
                paths: arena.list(paths), path_count: paths.count, verbs: arena.list(verbs), verb_count: verbs.count, points: arena.list(points), point_count: points.count,
                weights: arena.list(weights), weight_count: weights.count, samples: nil, sample_count: 0)
            let drawing = unsafe vector_drawing(
                paths: outlines, nodes: arena.list(nodes), node_count: nodes.count, shapes: arena.list(shapes), shape_count: shapes.count, groups: arena.list(groups), group_count: groups.count,
                instances: arena.list(instances), instances_count: instances.count, placements: arena.list(placements), placement_count: placements.count, strokes: arena.list(strokes),
                stroke_count: strokes.count, dashes: arena.list(dashes), dash_count: dashes.count, stations: arena.list(stations), station_count: stations.count, paints: arena.list(paints),
                paint_count: paints.count, stops: arena.list(tables.stops), stop_count: tables.stops.count, mesh_points: arena.list(tables.meshPoints), mesh_point_count: tables.meshPoints.count,
                sites: arena.list(tables.sites), site_count: tables.sites.count, levels: arena.list(levels), level_count: levels.count, images: nil, image_count: 0, encoding: encoding, inks: inks,
                process: process)
            var changed = vector_change()
            let stride = MemoryLayout<SIMD4<UInt32>>.stride
            func filled(_ count: Int) throws(RenderingError) -> [SIMD4<UInt32>] {
                var block = [SIMD4<UInt32>](repeating: .zero, count: count)
                let bytes = try block.withUnsafeMutableBytes { room throws(RenderingError) in
                    try unsafe RenderingError.written { refusal in
                        previous.withUnsafeBytes { held in
                            withUnsafePointer(to: drawing) { drawing in
                                unsafe vector_drawing_write(drawing, held.isEmpty ? nil : held.baseAddress, &changed, room.isEmpty ? nil : room.baseAddress, room.count, refusal)
                            }
                        }
                    }
                }
                let needed = (bytes + stride - 1) / stride
                return try needed <= count ? (needed == count ? block : Array(block.prefix(needed))) : filled(needed)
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
        Self(
            bounds: SIMD4(lowHalf: pointwiseMin(bounds.lowHalf, other.bounds.lowHalf), highHalf: pointwiseMax(bounds.highHalf, other.bounds.highHalf)), margin: max(margin, other.margin),
            viewport_margin: max(viewport_margin, other.viewport_margin))
    }
}

extension VectorPath { var record: vector_path { vector_path(verb_count: UInt32(verbs.count), sample_count: 0, seed: seed) } }
