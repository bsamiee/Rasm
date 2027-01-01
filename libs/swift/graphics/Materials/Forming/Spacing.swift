internal import Concurrency
internal import Dispatch
public import MaterialsLayout
public import ParametersLayout
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialSpacing: Identifiable, Sendable {
    public struct ID: Hashable, Sendable {
        public let place: String
        public let pattern: Int
    }

    public struct Control: Identifiable, Sendable {
        public let place: String
        public let unit: parameter_unit
        public let number: material_spacing_number

        public var id: String { place }
    }

    public let id: ID
    public let node: Int
    public let steps: shading_pattern_steps
    public let controls: [Control]
    private let binary: NativeLibrary
    private let fit: @convention(c) (shading_pattern_steps, material_tile) -> material_spacing_fit
    private let value: @convention(c) (shading_pattern_steps, material_spacing_number, material_tile) -> material_spacing_value

    @unsafe fileprivate init(_ record: material_spacing, in library: MaterialLibrary) {
        id = unsafe ID(place: String(cString: record.place), pattern: Int(record.pattern))
        (node, steps) = unsafe (record.node, record.steps)
        controls = unsafe UnsafeBufferPointer(start: record.controls, count: record.control_count).map { control in
            unsafe Control(place: String(cString: control.place), unit: control.unit, number: control.number)
        }
        binary = library.storage.owners.binary
        (fit, value) = (library.runtime.spacing_fit_read, library.runtime.spacing_value_read)
    }

    public func fit(on tile: material_tile) -> material_spacing_fit { withExtendedLifetime(binary) { fit(steps, tile) } }

    public func closing(_ control: Control, on tile: material_tile) -> (edit: MaterialDesign.Edit, value: Double, change: Float) {
        let found = withExtendedLifetime(binary) { value(steps, control.number, tile) }
        return (.set(control.place, found.value), found.value, found.change)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialProgram {
    @concurrent public func spacings() async throws(RenderingError) -> [MaterialSpacing] {
        try await withTaskExecutorPreference(DispatchQueue.global(qos: .userInitiated)) { () throws(RenderingError) in
            try RenderingError.checkCancellation()
            defer { extendLifetime(self) }
            var rows: UnsafePointer<material_spacing>?
            var count = 0
            try unsafe library.settled { error in unsafe library.runtime.program_spacings_read(handle, &rows, &count, error) }
            try RenderingError.checkCancellation()
            return unsafe UnsafeBufferPointer(start: rows, count: count).map { record in unsafe MaterialSpacing(record, in: library) }
        }
    }
}

extension MaterialProgram.Domain { public var tile: material_tile { material_tile(width: across == .periodic ? extent.x : 0, height: down == .periodic ? extent.y : 0, stretch: stretch) } }

extension material_tile_sizes { public var lengths: [Float] { (shorter == longer ? [shorter] : [shorter, longer]).filter { length in length > 0 && length.isFinite } } }

extension MaterialLibrary {
    public func widths(closing patterns: [shading_pattern_steps], near tile: material_tile) -> material_tile_sizes {
        withExtendedLifetime(self) { unsafe runtime.spacings_across_read(patterns, patterns.count, tile) }
    }

    public func heights(closing patterns: [shading_pattern_steps], near tile: material_tile) -> material_tile_sizes {
        withExtendedLifetime(self) { unsafe runtime.spacings_down_read(patterns, patterns.count, tile) }
    }
}
