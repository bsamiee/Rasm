public import Foundation
internal import Imaging
public import MaterialsLayout
@unsafe @preconcurrency public import Metal
public import OrderedCollections
public import ParametersLayout
public import Rendering
public import SchedulingLayout
public import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@safe public final class MaterialLibrary: Sendable {
    @dynamicMemberLookup public struct Parameter: Identifiable, Sendable {
        public let listed: RecordParameter
        public let part: String?
        public let scalar: parameter_scalar
        public let offset: Int
        public let lanes: Int
        public let count: Int
        public let flags: material_parameter_flags

        public var id: String { listed.name }

        public subscript<Value>(dynamicMember member: KeyPath<RecordParameter, Value>) -> Value { listed[keyPath: member] }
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
    let imaging: ImagingQueue
    let pictures = RasterCache<MaterialPicture, any MTLTexture>(.init(bytes: PixelBudget.memory.bytes / 4, unreadFrames: nil, idle: nil))
    let used = Mutex<[MaterialPicture: UsedPicture]>([:])
    public let queue: any MTL4CommandQueue
    public let stages: OrderedDictionary<String, Stage>
    public let chains: OrderedDictionary<String, Chain>
    public let channels: OrderedDictionary<String, Channel>
    public let profiles: OrderedDictionary<String, TextureProfile>
    public let deliveries: OrderedDictionary<String, MaterialDelivery>
    let properties: [material_property: Channel]
    let weights: [material_property: Weight]

    public var device: any MTLDevice { queue.device }

    @safe public convenience init(
        folder: URL, queue: any MTL4CommandQueue, archives: URL? = nil, shipped: URL? = nil, script: URL? = nil, memory: scheduling_memory = unsafe scheduling_memory()
    ) throws(RenderingError) {
        let adjacent = folder.appending(component: "lib\(Self.name).dylib")
        let (binary, resources) =
            switch FileManager.default.fileExists(atPath: adjacent.path(percentEncoded: false)) {
            case true: (adjacent, folder)
            case false: (folder.appending(path: "lib/\(adjacent.lastPathComponent)"), folder.appending(path: "share/\(Self.name)"))
            }
        let package = resources.appending(component: Self.name)
        try self.init(
            binary: binary, shaders: [(package.appendingPathExtension("metallib"), package.appendingPathExtension("json"))], queue: queue, archives: archives, shipped: shipped, script: script,
            memory: memory)
    }

    @safe public init(
        binary: URL, shaders: [(library: URL, listing: URL)], queue: any MTL4CommandQueue, archives: URL? = nil, shipped: URL? = nil, script: URL? = nil,
        memory: scheduling_memory = unsafe scheduling_memory()
    ) throws(RenderingError) {
        let (module, resolve) =
            switch unsafe NativeLibrary.resolve("material_interface_resolve", as: material_interface_resolver.self, in: binary.path(percentEncoded: false), keepLoaded: true) {
            case let resolved?: unsafe resolved
            case nil: throw RenderingError.unavailable(.materials)
            }
        let arena = RecordArena()
        defer { withExtendedLifetime((arena, queue, module)) {} }
        let runtime =
            switch unsafe resolve(interfaceDigestForMaterialsLayout) {
            case let table?: unsafe table.pointee
            case nil: throw RenderingError.unavailable(.materials)
            }
        let listings = try shaders.map { source throws(RenderingError) in
            try RenderingError.bridging(as: { .libraryNotFound(source.listing, $0) }) {
                let text = try Data(contentsOf: source.listing)
                return (text: text, interchange: try JSONDecoder().decode(Interchange.self, from: text))
            }
        }
        let sources = unsafe zip(shaders, listings).map { source, listing in
            unsafe material_shaders(
                path: arena.text(source.library.path(percentEncoded: false)), bytes: nil, size: 0,
                listing: UnsafeRawPointer(arena.copy(listing.text)).bindMemory(to: CChar.self, capacity: listing.text.count), listing_size: listing.text.count)
        }
        let path = { (file: URL) in unsafe arena.text(file.path(percentEncoded: false)) }
        let opening = unsafe scheduling_opening(archives: archives.map(path), shipped: shipped.map(path), script: script.map(path), kept: 0, memory: memory)
        imaging = try Renderer.shared(for: queue.device).imageContext(color: PixelContract(prefersDisplayP3: false, isDeep: true))
        let handle = try unsafe runtime.made { library, error in
            unsafe runtime.library_open(
                interfaceDigestForMaterialsLayout, Unmanaged.passUnretained(queue as AnyObject).toOpaque(), arena.copy(sources), sources.count, arena.copy([opening]), library, error)
        }
        self.binary = module
        self.runtime = runtime
        self.queue = queue
        stages = unsafe Self.listed(runtime.library_stages_read, in: handle, Stage.init, by: \.name)
        chains = unsafe Self.listed(runtime.library_chains_read, in: handle, Chain.init, by: \.name)
        let channels = unsafe Self.listed(runtime.library_channels_read, in: handle, Channel.init, by: \.name)
        func rows<Row>(_ key: KeyPath<Interchange, [String: Row]?>) -> OrderedDictionary<String, Row> {
            let stated = listings.lazy.compactMap { listing in listing.interchange[keyPath: key] }.first ?? [:]
            return OrderedDictionary(uniqueKeysWithValues: stated.sorted { one, other in one.key < other.key })
        }
        self.channels = channels
        properties = Dictionary(channels.values.map { channel in (channel.property, channel) }) { first, _ in first }
        deliveries = rows(\.deliveries).mapValues { row in MaterialDelivery(row, naming: channels) }
        do throws(RenderingError) {
            let stated = try rows(\.profiles).map { name, rows throws(RenderingError) in (name, TextureProfile(name, try rows.map { row throws(RenderingError) in try row.file(naming: channels) })) }
            profiles = OrderedDictionary(uniqueKeysWithValues: stated)
            weights = try Self.weights(in: rows(\.weights), naming: channels)
        } catch {
            unsafe runtime.library_destroy(handle)
            throw error
        }
        unsafe self.handle = handle
    }

    deinit { withExtendedLifetime((binary, queue)) { unsafe runtime.library_destroy(handle) } }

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

    public var usage: scheduling_usage { withExtendedLifetime(self) { unsafe runtime.library_usage_read(handle) } }

}

extension MaterialLibrary.Parameter {
    fileprivate init(_ record: material_parameter) {
        let subject = unsafe String(cString: record.subject)
        part = unsafe record.part.map { name in unsafe String(cString: name) }
        (scalar, flags) = unsafe (record.scalar, material_parameter_flags(rawValue: record.flags))
        (offset, lanes, count) = unsafe (Int(record.offset), Int(record.lanes), Int(record.count))
        let cases = unsafe UnsafeBufferPointer(start: record.cases, count: record.case_count).map { held in
            let name = unsafe String(cString: held.name)
            return unsafe RecordParameter.Case(name: name, title: name, meaning: nil, value: held.value)
        }
        listed = unsafe RecordParameter(
            name: String(cString: record.name), title: String(cString: record.title), meaning: String(cString: record.meaning), subject: subject.isEmpty ? nil : subject,
            kind: RecordParameter.Kind(record.kind), unit: record.unit, code: String(cString: record.code), isWhole: ![parameter_scalar_float32, parameter_scalar_float16].contains(record.scalar),
            isSeed: flags.contains(.seed), limits: record.least...max(record.least, record.most), usual: record.usual_least...max(record.usual_least, record.usual_most), cases: cases)
    }
}

extension RecordParameter.Kind {
    fileprivate init(_ kind: material_parameter_kind) {
        self =
            switch kind {
            case .number: .number
            case .color: .color
            case .choice: .choice
            case .entry: .entry
            case .surface: .surface
            case .field: .field
            case .word: .word
            case .part: .part
            case .picture: .picture
            case .guide: .guide
            case .response: .response
            case .rows: .rows
            }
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
            uniqueKeysWithValues: UnsafeBufferPointer(start: record.parameters, count: record.parameter_count).map(MaterialLibrary.Parameter.init).map { parameter in (parameter.id, parameter) })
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

protocol LibraryRecord {
    associatedtype Record: BitwiseCopyable

    @unsafe func record(in library: MaterialLibrary, arena: RecordArena) throws(RenderingError) -> Record
}

extension RecordArena {
    @unsafe func lowered<Value: LibraryRecord>(_ value: Value?, in library: MaterialLibrary) throws(RenderingError) -> UnsafePointer<Value.Record>? {
        try unsafe stored(value.map { value throws(RenderingError) in try unsafe value.record(in: library, arena: self) })
    }

    @unsafe func lowered<Value: LibraryRecord>(_ values: [Value], in library: MaterialLibrary) throws(RenderingError) -> (first: UnsafePointer<Value.Record>?, count: Int) {
        let records = try values.map { value throws(RenderingError) in try unsafe value.record(in: library, arena: self) }
        return unsafe (buffer(records), records.count)
    }

    @unsafe func copy<Value: BitwiseCopyable>(_ elements: some Collection<Value>) -> UnsafePointer<Value> {
        let count = elements.count
        let first = unsafe room(count * MemoryLayout<Value>.stride).bindMemory(to: Value.self, capacity: count)
        _ = unsafe UnsafeMutableBufferPointer(start: first, count: count).initialize(fromContentsOf: elements)
        return unsafe UnsafePointer(first)
    }

    @unsafe func buffer<Value: BitwiseCopyable>(_ elements: some Collection<Value>) -> UnsafePointer<Value>? { unsafe elements.isEmpty ? nil : copy(elements) }

    @unsafe func stored<Value: BitwiseCopyable>(_ value: Value?) -> UnsafePointer<Value>? { unsafe value.map { held in unsafe copy(CollectionOfOne(held)) } }

    @unsafe func text(_ text: String) -> UnsafePointer<CChar> { unsafe copy(text.utf8CString) }
}

@unsafe private func texts(_ first: UnsafePointer<UnsafePointer<CChar>>?, _ count: Int) -> [String] {
    unsafe UnsafeBufferPointer(start: first, count: count).map { text in unsafe String(cString: text) }
}

extension material_interface {
    @unsafe func settled(_ call: (UnsafeMutablePointer<UnsafePointer<material_error>?>) -> material_status) throws(RenderingError) {
        try unsafe RenderingError.settling({ (error: UnsafeMutablePointer<UnsafePointer<material_error>?>) in unsafe scheduling_status(call(error)) }) { status, error in
            defer { unsafe error_destroy(error) }
            return unsafe RenderingError(status, error.pointee)
        }
    }

    @unsafe func made<Handle>(_ call: (UnsafeMutablePointer<Handle?>, UnsafeMutablePointer<UnsafePointer<material_error>?>) -> material_status) throws(RenderingError) -> Handle {
        try unsafe RenderingError.made(.materials) { made throws(RenderingError) in try unsafe settled { error in unsafe call(made, error) } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary {
    @unsafe func opaque(_ resource: any MTLResource) throws(RenderingError) -> UnsafeMutableRawPointer {
        try RenderingError.require(resource.device === device, .sameDevice)
        return unsafe Unmanaged.passUnretained(resource as AnyObject).toOpaque()
    }
}
