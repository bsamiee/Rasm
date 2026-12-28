public import Foundation
public import MaterialsLayout
internal import MemberwiseInit
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Material: Sendable {
    @MemberwiseInit(.public) public struct Control: Sendable {
        @Init(label: "_") public var parameter: String
        @Init(label: "following") public var field: Int
        public var lanes: Range<Int>? = nil
        public var lane: field_lane = .each
        public var reach: field_reach = .texel
        public var knots: [field_knot] = []
        public var blend: field_blend = .smooth
        public var measure: field_measure = .value
    }

    @MemberwiseInit(.public) public struct Node: Sendable {
        @Init(label: "_") public var stage: String
        @Init(label: "_") public var record: Data
        public var controls: [Control] = []
        public var before: Int
        public var second: Int = 0
        public var base: String? = nil
        public var name: String? = nil

        public init<Record: BitwiseCopyable>(_ record: Record, controls: [Control] = [], before: Int, second: Int = 0, base: String? = nil, name: String? = nil) {
            let bytes = withUnsafeBytes(of: record) { bytes in unsafe Data(bytes) }
            self.init(String(describing: Record.self), bytes, controls: controls, before: before, second: second, base: base, name: name)
        }
    }

    public var nodes: [Node] = []
    public var fields: [Node] = []
    public var formed: Int = 0

    // --- [COMPOSING]

    public func field<Record: BitwiseCopyable>(_ record: Record, controls: [Control] = [], reading first: Int = 0, _ second: Int = 0, name: String? = nil) -> Self {
        Self(nodes: nodes, fields: fields + [Node(record, controls: controls, before: first, second: second, name: name)], formed: formed)
    }

    public func then<Record: BitwiseCopyable>(_ record: Record, controls: [Control] = [], base: String? = nil, name: String? = nil) -> Self {
        Self(nodes: nodes + [Node(record, controls: controls, before: nodes.count, base: base, name: name)], fields: fields, formed: formed)
    }

    public func then(_ next: Self) -> Self {
        let root = next.nodes.indices.reversed().reduce(next.nodes.count) { surface, index in
            let before = next.nodes[index].before
            return surface == index + 1 && before > 0 ? before : surface
        }
        let boundary = formed == 0 && next.formed > 0 ? nodes.count + next.formed : formed
        let moved = next.moved(by: self, attaching: root)
        return Self(nodes: nodes + moved.nodes, fields: fields + moved.fields, formed: boundary)
    }

    public func joined<Record: BitwiseCopyable>(with other: Self, by record: Record, controls: [Control] = [], base: String? = nil, name: String? = nil) -> Self {
        let moved = other.moved(by: self)
        let both = nodes + moved.nodes
        return Self(nodes: both + [Node(record, controls: controls, before: nodes.count, second: both.count, base: base, name: name)], fields: fields + moved.fields, formed: formed)
    }

    public func weathered(by next: Self) -> Self { Self(nodes: nodes, fields: fields, formed: nodes.count).then(next) }

    private func moved(by earlier: Self, attaching root: Int? = nil) -> (nodes: [Node], fields: [Node]) {
        func following(_ controls: [Control]) -> [Control] {
            controls.map { stated in
                var control = stated
                control.field = stated.field + earlier.fields.count
                return control
            }
        }
        func shifted(_ node: Node, by count: Int, isAttached: Bool) -> Node {
            var next = node
            next.controls = following(node.controls)
            next.before = node.before == 0 && !isAttached ? 0 : node.before + count
            next.second = node.second == 0 ? 0 : node.second + count
            return next
        }
        return (
            nodes.enumerated().map { index, node in shifted(node, by: earlier.nodes.count, isAttached: root == index + 1) },
            fields.map { field in shifted(field, by: earlier.fields.count, isAttached: false) }
        )
    }

    // --- [RECORDS]

    @unsafe func graph(in library: MaterialLibrary, arena: Arena) throws(RenderingError) -> UnsafePointer<material_graph> {
        let stages = try unsafe nodes.map { node throws(RenderingError) in try unsafe node.record(in: library, arena: arena) }
        let drivers = try unsafe fields.map { field throws(RenderingError) in try unsafe field.record(in: library, arena: arena) }
        return unsafe arena.copy(
            CollectionOfOne(
                material_graph(
                    nodes: arena.copy(stages), count: stages.count, formed: formed, fields: arena.buffer(drivers), field_count: drivers.count, images: nil, image_count: 0, variants: nil,
                    variant_count: 0)))
    }
}

extension Material.Node {
    @unsafe fileprivate func record(in library: MaterialLibrary, arena: Arena) throws(RenderingError) -> material_node {
        switch (UInt32(exactly: before), UInt32(exactly: second)) {
        case (let before?, let second?):
            let following = try unsafe controls.map { control throws(RenderingError) in try unsafe control.record(of: stage, in: library, arena: arena) }
            let entry = unsafe material_entry(
                place: arena.copy("".utf8CString), name: name.map { name in unsafe arena.copy(name.utf8CString) }, base: base.map { base in unsafe arena.copy(base.utf8CString) }, source: nil)
            return unsafe material_node(
                stage: arena.copy(stage.utf8CString), place: nil, record: UnsafeRawPointer(arena.copy(record)), standard: nil, size: record.count, controls: arena.buffer(following),
                control_count: following.count, held: nil, held_count: 0, entries: arena.copy(CollectionOfOne(entry)), entry_count: 1, stated: nil, stated_count: 0, before: before, second: second)
        default: throw .unmet(.parameters)
        }
    }
}

extension Material.Control {
    @unsafe fileprivate func record(of stage: String, in library: MaterialLibrary, arena: Arena) throws(RenderingError) -> field_control {
        switch library.place(of: parameter, in: stage) {
        case let (stated, offset)?:
            let available = 0..<stated.lanes
            let lanes = lanes ?? available
            try RenderingError.require(!lanes.isEmpty && lanes.clamped(to: available) == lanes, .parameters)
            let response = unsafe field_response(knots: field_knot_rows(first: arena.buffer(knots), count: UInt32(knots.count), offset: 0), blend: blend, measure: measure)
            return unsafe field_control(
                response: response, field: UInt32(field), lane: lane, reach: reach, offset: UInt32(offset + lanes.lowerBound * stated.width), lanes: UInt32(lanes.count),
                scalar: stated.scalar, rows: 0, row: 0)
        case nil: throw .functionNotFound(["\(stage).\(parameter)"])
        }
    }
}

extension MaterialLibrary {
    fileprivate func place(of path: String, in stage: String) -> (parameter: Parameter, offset: Int)? {
        let members = path.split(separator: ".")
        let start = members.first.flatMap { name in stages[stage]?.parameters[String(name)] }.map { parameter in (parameter: parameter, offset: parameter.offset) }
        return members.dropFirst().reduce(start) { held, name in
            held.flatMap { held in
                held.parameter.part.flatMap { part in stages[part]?.parameters[String(name)] }.map { member in (member, held.offset + member.offset) }
            }
        }
    }
}
