public import Foundation
public import MaterialsLayout
@unsafe @preconcurrency public import Metal
public import OrderedCollections
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@safe public final class MaterialLibrary: Sendable {
    public struct Parameter: Sendable {
        public let path: String
        public let meaning: String
        public let unit: String
        public let scalar: material_scalar
        public let offset: Int
        public let lanes: Int
        public let limits: ClosedRange<Double>
        public let usual: ClosedRange<Double>
        public let cases: OrderedDictionary<String, Int64>
        public let isColor: Bool

        func byteOffset(of lane: Int) -> Int { offset + lane * Int(material_scalar_size(scalar)) }

        func containsColor(at byte: Int) -> Bool { isColor && (offset..<byteOffset(of: min(lanes, SIMD3<Float>.scalarCount))).contains(byte) }
    }

    public struct Preset: Sendable {
        public let record: Data
        public let entries: [String: String]
        public let source: String?
    }

    public struct Stage: Sendable {
        public let name: String
        public let size: Int
        public let role: material_role
        public let surfaces: Int
        public let width: Float
        public let presets: [String: Preset]
        public let parameters: [String: Parameter]
        public let parts: [String: (part: String, offset: Int)]
    }

    public struct Channel: Sendable {
        public let name: String
        public let exchange: String
        public let meaning: String
        public let unit: String
        public let property: material_property
        public let lanes: Int
        public let isColor: Bool
        public let limits: ClosedRange<Float>
        public let unformed: SIMD4<Float>
    }

    private static let name = "rasm-material-shaders"

    private let binary: NativeLibrary
    let runtime: material_interface
    let handle: material_library
    public let device: any MTLDevice
    public let stages: [String: Stage]
    public let parts: [String: Stage]
    public let channels: [String: Channel]

    public convenience init(folder: URL, device: any MTLDevice, archives: URL? = nil) throws(RenderingError) {
        let adjacent = folder.appending(component: "lib\(Self.name).dylib")
        let (binary, resources) =
            switch FileManager.default.fileExists(atPath: adjacent.path(percentEncoded: false)) {
            case true: (adjacent, folder)
            case false: (folder.appending(path: "lib/\(adjacent.lastPathComponent)"), folder.appending(path: "share/\(Self.name)"))
            }
        let package = resources.appending(component: Self.name)
        try self.init(binary: binary, shaders: [(package.appendingPathExtension("metallib"), package.appendingPathExtension("json"))], device: device, archives: archives)
    }

    public init(binary: URL, shaders: [(library: URL, listing: URL)], device: any MTLDevice, archives: URL? = nil) throws(RenderingError) {
        let (module, resolve) =
            switch unsafe NativeLibrary.resolve("material_interface_resolve", as: material_interface_resolver.self, in: binary.path(percentEncoded: false), keepLoaded: true) {
            case let resolved?: unsafe resolved
            case nil: throw RenderingError.unavailable(.materials)
            }
        let arena = Arena()
        defer { withExtendedLifetime((arena, device, module)) {} }
        let runtime =
            switch unsafe resolve(interfaceDigestForMaterialsLayout) {
            case let table?: unsafe table.pointee
            case nil: throw RenderingError.unavailable(.materials)
            }
        let sources = try unsafe shaders.map { source throws(RenderingError) in
            let text = try RenderingError.bridging(as: { .libraryNotFound(source.listing, $0) }) { try Data(contentsOf: source.listing) }
            return unsafe material_shaders(
                path: arena.copy(source.library.path(percentEncoded: false).utf8CString), bytes: nil, size: 0,
                listing: UnsafeRawPointer(arena.copy(text)).bindMemory(to: CChar.self, capacity: text.count), listing_size: text.count)
        }
        let kept = archives?.path(percentEncoded: false)
        let handle = try unsafe runtime.made { library, error in
            unsafe runtime.library_open(interfaceDigestForMaterialsLayout, Unmanaged.passUnretained(device as AnyObject).toOpaque(), arena.copy(sources), sources.count, kept, library, error)
        }
        self.binary = module
        self.runtime = runtime
        self.device = device
        stages = unsafe Self.listed { records in unsafe runtime.library_stages_read(handle, records) }
        parts = unsafe Self.listed { records in unsafe runtime.library_parts_read(handle, records) }
        var listed: UnsafePointer<material_channel>?
        let count = unsafe runtime.library_channels_read(handle, &listed)
        channels = unsafe Dictionary(uniqueKeysWithValues: UnsafeBufferPointer(start: listed, count: count).lazy.map(Channel.init).map { channel in (channel.name, channel) })
        unsafe self.handle = handle
    }

    deinit { withExtendedLifetime((binary, device)) { unsafe runtime.library_destroy(handle) } }

    func require(_ source: MaterialLibrary) throws(RenderingError) {
        try RenderingError.require(source.device === device, .sameDevice)
        try RenderingError.require(source === self, .sameLibrary)
    }

    private static func listed(_ read: (UnsafeMutablePointer<UnsafePointer<material_stage>?>) -> Int) -> [String: Stage] {
        var records: UnsafePointer<material_stage>?
        let count = unsafe read(&records)
        return unsafe Dictionary(uniqueKeysWithValues: UnsafeBufferPointer(start: records, count: count).lazy.map(Stage.init).map { stage in (stage.name, stage) })
    }

    public var usage: material_usage { withExtendedLifetime(self) { unsafe runtime.library_usage_read(handle) } }

    public func material(_ stage: String, _ preset: String? = nil, varying: [Material.Control] = []) throws(RenderingError) -> Material {
        let listed =
            switch stages[stage] {
            case let listed?: listed
            case nil: throw RenderingError.functionNotFound([stage])
            }
        let base = try preset.map { name throws(RenderingError) in
            switch listed.presets[name] {
            case let preset?: preset
            case nil: throw .functionNotFound(["\(stage).\(name)"])
            }
        }
        return Material(nodes: [.init(stage, base?.record ?? Data(count: listed.size), varying: varying, before: 0, base: preset, entries: base?.entries ?? [:])])
    }
}

extension MaterialLibrary.Parameter {
    fileprivate init(_ record: material_parameter) {
        path = unsafe String(cString: record.path)
        meaning = unsafe String(cString: record.meaning)
        unit = unsafe String(cString: record.code)
        (scalar, offset, lanes) = unsafe (record.scalar, Int(record.offset), Int(record.lanes))
        limits = unsafe record.least...max(record.least, record.most)
        usual = unsafe record.usual_least...max(record.usual_least, record.usual_most)
        cases = unsafe OrderedDictionary(uniqueKeysWithValues: UnsafeBufferPointer(start: record.cases, count: record.case_count).map { held in unsafe (String(cString: held.name), held.value) })
        isColor = unsafe record.color != 0
    }
}

extension MaterialLibrary.Stage {
    fileprivate init(_ record: material_stage) {
        name = unsafe String(cString: record.name)
        (size, role, surfaces, width) = unsafe (record.size, record.role, Int(record.surfaces), record.width)
        presets = unsafe Dictionary(
            uniqueKeysWithValues: UnsafeBufferPointer(start: record.presets, count: record.preset_count).map { preset in
                let entries = unsafe UnsafeBufferPointer(start: preset.entries, count: preset.entry_count).map { entry in unsafe (String(cString: entry.place), String(cString: entry.name)) }
                return unsafe (
                    String(cString: preset.name),
                    MaterialLibrary.Preset(
                        record: Data(bytes: preset.record, count: record.size), entries: Dictionary(uniqueKeysWithValues: entries), source: preset.source.map { unsafe String(cString: $0) })
                )
            })
        parameters = unsafe Dictionary(
            uniqueKeysWithValues: UnsafeBufferPointer(start: record.parameters, count: record.parameter_count).lazy.map(MaterialLibrary.Parameter.init).map { parameter in (parameter.path, parameter) }
        )
        parts = unsafe Dictionary(
            uniqueKeysWithValues: UnsafeBufferPointer(start: record.members, count: record.member_count).map { member in
                unsafe (String(cString: member.path), (part: String(cString: member.part), offset: Int(member.offset)))
            })
    }
}

extension MaterialLibrary.Channel {
    fileprivate init(_ record: material_channel) {
        name = unsafe String(cString: record.name)
        exchange = unsafe String(cString: record.exchange)
        meaning = unsafe String(cString: record.meaning)
        unit = unsafe String(cString: record.code)
        (property, lanes, isColor) = unsafe (record.property, Int(record.lanes), record.color != 0)
        limits = unsafe record.least...max(record.least, record.most)
        unformed = unsafe record.unformed
    }
}

// --- [NATIVE] --------------------------------------------------------------------------

@safe final class Arena {
    private var held = unsafe [UnsafeMutableRawBufferPointer]()

    @unsafe func copy<Value: BitwiseCopyable>(_ elements: some Collection<Value>) -> UnsafePointer<Value> {
        let capacity = max(elements.count, 1)
        let first = UnsafeMutablePointer<Value>.allocate(capacity: capacity)
        let stored = unsafe UnsafeMutableBufferPointer(start: first, count: capacity)
        _ = unsafe stored.initialize(fromContentsOf: elements)
        unsafe held.append(UnsafeMutableRawBufferPointer(stored))
        return unsafe UnsafePointer(first)
    }

    @unsafe func buffer<Value: BitwiseCopyable>(_ elements: some Collection<Value>) -> UnsafePointer<Value>? { unsafe elements.isEmpty ? nil : copy(elements) }

    @unsafe func stored<Value: BitwiseCopyable>(_ value: Value?) -> UnsafePointer<Value>? { unsafe value.map { held in unsafe copy(CollectionOfOne(held)) } }

    deinit { unsafe held.forEach { buffer in unsafe buffer.deallocate() } }
}

extension material_interface {
    @unsafe func settled(_ call: (UnsafeMutablePointer<material_error?>) -> material_status) throws(RenderingError) {
        var error: material_error?
        defer { unsafe error_destroy(error) }
        let status = unsafe call(&error)
        var failure: NSError {
            let (text, spot) = unsafe (String(cString: error_message_read(error)), String(cString: error_place_read(error)))
            let details: [String: String?] = [NSLocalizedDescriptionKey: text, NSLocalizedFailureReasonErrorKey: spot.isEmpty ? nil : spot]
            return NSError(domain: "Materials", code: Int(status.rawValue), userInfo: details.compactMapValues(\.self))
        }
        switch status {
        case .done: ()
        case .stalled: throw .renderStalled(failure)
        default: throw .renderFailed(failure)
        }
    }

    @unsafe func made<Handle>(_ call: (UnsafeMutablePointer<Handle?>, UnsafeMutablePointer<material_error?>) -> material_status) throws(RenderingError) -> Handle {
        var value: Handle?
        try unsafe settled { error in unsafe call(&value, error) }
        return switch value {
        case let handle?: handle
        case nil: throw .unavailable(.materials)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary {
    @unsafe func opaque(_ resource: any MTLResource) throws(RenderingError) -> UnsafeMutableRawPointer {
        try RenderingError.require(resource.device === device, .sameDevice)
        return unsafe Unmanaged.passUnretained(resource as AnyObject).toOpaque()
    }
}
