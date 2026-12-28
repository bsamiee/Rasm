public import Foundation
public import MaterialsLayout
@unsafe @preconcurrency public import Metal
public import OrderedCollections
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@safe public final class MaterialLibrary: Sendable {
    public struct Parameter: Identifiable, Sendable {
        public let name: String
        public let title: String
        public let meaning: String
        public let subject: String
        public let kind: material_parameter_kind
        public let part: String?
        public let unit: parameter_unit
        public let code: String
        public let scalar: parameter_scalar
        public let offset: Int
        public let lanes: Int
        public let count: Int
        public let limits: ClosedRange<Double>
        public let usual: ClosedRange<Double>
        public let cases: OrderedDictionary<String, Int64>
        public let flags: material_parameter_flags

        public var id: String { name }
        var width: Int { Int(parameter_scalar_size(scalar)) }

        public func measurement(_ number: Double) -> Measurement<Dimension>? { unit.dimension.map { dimension in Measurement(value: number, unit: dimension) } }

        public func number<Unit: Dimension>(_ measurement: Measurement<Unit>) -> Double? { (unit.dimension as? Unit).map { dimension in measurement.converted(to: dimension).value } }
    }

    public struct Preset: Sendable {
        public let title: String
        public let family: String
        public let synonyms: [String]
        public let source: String?
        public let record: Data
        public let entries: [MaterialDesign.Entry]
    }

    public struct Stage: Sendable {
        public let name: String
        public let title: String
        public let meaning: String
        public let family: String
        public let subject: String
        public let synonyms: [String]
        public let size: Int
        public let role: material_role
        public let surfaces: Int
        public let lanes: Int
        public let width: Float
        public let presets: OrderedDictionary<String, Preset>
        public let parameters: OrderedDictionary<String, Parameter>
    }

    public struct Chain: Sendable {
        public let name: String
        public let title: String
        public let text: String
        public let family: String
        public let subject: String
        public let synonyms: [String]
        public let source: String?
        public let role: material_role
        public let width: Float
    }

    public struct Match: Sendable {
        public let stage: Stage
        public let presets: [String]
    }

    public struct Channel: Sendable {
        public let name: String
        public let exchange: String
        public let meaning: String
        public let unit: parameter_unit
        public let code: String
        public let property: material_property
        public let lanes: Int
        public let isColor: Bool
        public let limits: ClosedRange<Float>
        public let unformed: SIMD4<Float>
    }

    private static let name = "rasm-materials"

    private let binary: NativeLibrary
    let runtime: material_interface
    let handle: material_library
    let pictures: PictureCache
    public let device: any MTLDevice
    public let stages: OrderedDictionary<String, Stage>
    public let chains: OrderedDictionary<String, Chain>
    public let channels: OrderedDictionary<String, Channel>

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
        pictures = try PictureCache(on: device)
        let handle = try unsafe runtime.made { library, error in
            unsafe runtime.library_open(interfaceDigestForMaterialsLayout, Unmanaged.passUnretained(device as AnyObject).toOpaque(), arena.copy(sources), sources.count, kept, library, error)
        }
        self.binary = module
        self.runtime = runtime
        self.device = device
        stages = unsafe Self.listed(runtime.library_stages_read, in: handle, Stage.init, by: \.name)
        chains = unsafe Self.listed(runtime.library_chains_read, in: handle, Chain.init, by: \.name)
        channels = unsafe Self.listed(runtime.library_channels_read, in: handle, Channel.init, by: \.name)
        unsafe self.handle = handle
    }

    deinit { withExtendedLifetime((binary, device)) { unsafe runtime.library_destroy(handle) } }

    func require(_ source: MaterialLibrary) throws(RenderingError) {
        try RenderingError.require(source.device === device, .sameDevice)
        try RenderingError.require(source === self, .sameLibrary)
    }

    @unsafe private static func listed<Record, Value>(
        _ read: (material_library, UnsafeMutablePointer<UnsafePointer<Record>?>) -> Int, in library: material_library, _ value: (Record) -> Value, by name: KeyPath<Value, String>
    ) -> OrderedDictionary<String, Value> {
        var records: UnsafePointer<Record>?
        let count = unsafe read(library, &records)
        return unsafe OrderedDictionary(uniqueKeysWithValues: UnsafeBufferPointer(start: records, count: count).map(value).map { value in (value[keyPath: name], value) })
    }

    public var usage: material_usage { withExtendedLifetime(self) { unsafe runtime.library_usage_read(handle) } }

}

extension MaterialLibrary.Parameter {
    fileprivate init(_ record: material_parameter) {
        name = unsafe String(cString: record.name)
        title = unsafe String(cString: record.title)
        meaning = unsafe String(cString: record.meaning)
        subject = unsafe String(cString: record.subject)
        part = unsafe record.part.map { name in unsafe String(cString: name) }
        code = unsafe String(cString: record.code)
        (kind, unit, scalar) = unsafe (record.kind, record.unit, record.scalar)
        (offset, lanes, count) = unsafe (Int(record.offset), Int(record.lanes), Int(record.count))
        limits = unsafe record.least...max(record.least, record.most)
        usual = unsafe record.usual_least...max(record.usual_least, record.usual_most)
        cases = unsafe OrderedDictionary(uniqueKeysWithValues: UnsafeBufferPointer(start: record.cases, count: record.case_count).map { held in unsafe (String(cString: held.name), held.value) })
        flags = unsafe material_parameter_flags(rawValue: record.flags)
    }
}

extension MaterialLibrary.Preset {
    fileprivate init(_ record: material_preset) {
        let node = unsafe record.node.pointee
        title = unsafe String(cString: record.title)
        family = unsafe String(cString: record.family)
        synonyms = unsafe texts(record.synonyms, record.synonym_count)
        source = unsafe record.source.map { text in unsafe String(cString: text) }
        self.record = unsafe Data(bytes: node.record, count: node.size)
        entries = unsafe UnsafeBufferPointer(start: node.entries, count: node.entry_count).map { entry in unsafe MaterialDesign.Entry(entry) }
    }

    fileprivate var words: [String] { [title, family] + synonyms + [source].compactMap(\.self) + entries.compactMap(\.name) }
}

extension MaterialLibrary.Stage {
    fileprivate init(_ record: material_stage) {
        name = unsafe String(cString: record.name)
        title = unsafe String(cString: record.title)
        meaning = unsafe String(cString: record.meaning)
        family = unsafe String(cString: record.family)
        subject = unsafe String(cString: record.subject)
        synonyms = unsafe texts(record.synonyms, record.synonym_count)
        (size, role, surfaces, lanes, width) = unsafe (record.size, record.role, Int(record.surfaces), Int(record.lanes), record.width)
        presets = unsafe OrderedDictionary(
            uniqueKeysWithValues: UnsafeBufferPointer(start: record.presets, count: record.preset_count).map { preset in unsafe (String(cString: preset.name), MaterialLibrary.Preset(preset)) })
        parameters = unsafe OrderedDictionary(
            uniqueKeysWithValues: UnsafeBufferPointer(start: record.parameters, count: record.parameter_count).map(MaterialLibrary.Parameter.init).map { parameter in (parameter.name, parameter) })
    }
}

extension MaterialLibrary.Chain {
    fileprivate init(_ record: material_chain) {
        name = unsafe String(cString: record.name)
        title = unsafe String(cString: record.title)
        text = unsafe String(cString: record.text)
        family = unsafe String(cString: record.family)
        subject = unsafe String(cString: record.subject)
        synonyms = unsafe texts(record.synonyms, record.synonym_count)
        source = unsafe record.source.map { text in unsafe String(cString: text) }
        (role, width) = unsafe (record.role, record.width)
    }
}

extension MaterialLibrary.Channel {
    fileprivate init(_ record: material_channel) {
        name = unsafe String(cString: record.name)
        exchange = unsafe String(cString: record.exchange)
        meaning = unsafe String(cString: record.meaning)
        code = unsafe String(cString: record.code)
        (unit, property, lanes, isColor) = unsafe (record.unit, record.property, Int(record.lanes), record.color != 0)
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

@unsafe private func texts(_ first: UnsafePointer<UnsafePointer<CChar>>?, _ count: Int) -> [String] {
    unsafe UnsafeBufferPointer(start: first, count: count).map { text in unsafe String(cString: text) }
}

extension material_interface {
    @unsafe func settled(_ call: (UnsafeMutablePointer<UnsafePointer<material_error>?>) -> material_status) throws(RenderingError) {
        var error: UnsafePointer<material_error>?
        defer { unsafe error_destroy(error) }
        let status = unsafe call(&error)
        var refusal: MaterialRefusal { unsafe MaterialRefusal(status, error?.pointee) }
        switch status {
        case .done: ()
        case .cancelled: throw .cancelled
        case .stalled: throw .renderStalled(refusal as NSError)
        default: throw .renderFailed(refusal as NSError)
        }
    }

    @unsafe func made<Handle>(_ call: (UnsafeMutablePointer<Handle?>, UnsafeMutablePointer<UnsafePointer<material_error>?>) -> material_status) throws(RenderingError) -> Handle {
        var value: Handle?
        try unsafe settled { error in unsafe call(&value, error) }
        return switch value {
        case let handle?: handle
        case nil: throw .unavailable(.materials)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary.Stage { fileprivate var words: [String] { [name, title, family] + synonyms } }

extension MaterialLibrary {
    public func search(_ text: String) -> [Match] {
        let words = text.split(whereSeparator: \.isWhitespace)
        func holds(_ texts: [String]) -> Bool { words.allSatisfy { word in texts.contains { held in held.localizedStandardContains(word) } } }
        let found = stages.values.filter { stage in stage.role != .part }.compactMap { stage -> (isNamed: Bool, match: Match)? in
            let stated = stage.words + stage.parameters.values.flatMap { parameter in [parameter.title, parameter.meaning, parameter.subject] }
            let presets = stage.presets.filter { name, preset in holds(stage.words + [name] + preset.words) }.keys.elements
            return switch (holds(stated), presets.isEmpty) {
            case (false, true): nil
            case (true, true): (holds(stage.words), Match(stage: stage, presets: stage.presets.keys.elements))
            case (_, false): (holds(stage.words) || presets.contains { name in holds(stage.words + [name]) }, Match(stage: stage, presets: presets))
            }
        }
        return (found.filter(\.isNamed) + found.filter { entry in !entry.isNamed }).map(\.match)
    }

    @unsafe func opaque(_ resource: any MTLResource) throws(RenderingError) -> UnsafeMutableRawPointer {
        try RenderingError.require(resource.device === device, .sameDevice)
        return unsafe Unmanaged.passUnretained(resource as AnyObject).toOpaque()
    }
}
