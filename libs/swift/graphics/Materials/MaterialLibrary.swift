internal import Algorithms
internal import Encoding
internal import Files
public import Foundation
internal import Imaging
public import MaterialsLayout
@unsafe @preconcurrency public import Metal
public import OrderedCollections
public import ParametersLayout
public import Rendering
public import SchedulingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

protocol LibraryRecord {
    associatedtype Record

    @unsafe func record(in library: MaterialLibrary, arena: RecordArena) throws(RenderingError) -> Record
}

@safe public final class MaterialLibrary: Sendable {
    public enum Source: Sendable {
        case file(URL)
        case bytes(Data)
    }

    @dynamicMemberLookup public struct Parameter: Identifiable, Sendable {
        public let listed: RecordParameter
        public let part: String?
        public let scalar: parameter_scalar
        public let offset: Int
        public let lanes: Int
        public let count: Int
        public let flags: material_parameter_flags
        public let input: (unit: parameter_unit, code: String, span: ClosedRange<Double>)?

        public var id: String { listed.name }

        public subscript<Value>(dynamicMember member: KeyPath<RecordParameter, Value>) -> Value { listed[keyPath: member] }
    }

    @safe public struct Preset: Sendable {
        public let title: String
        public let family: String
        public let synonyms: [String]
        public let source: String?
        public let entries: [MaterialDesign.Entry]
        let stage: String
        let storage: Storage
        private let index: Int

        @unsafe var record: material_preset { unsafe storage.presets(of: stage)[index] }

        @unsafe public func withUnsafeBytes<Value, Failure: Error>(_ read: (UnsafeRawBufferPointer) throws(Failure) -> Value) throws(Failure) -> Value {
            defer { extendLifetime(storage) }
            let node = unsafe record.node.pointee
            return try unsafe read(UnsafeRawBufferPointer(start: node.record, count: node.size))
        }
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
        public let parameters: OrderedDictionary<String, Parameter>
        private let storage: Storage

        public var presets: OrderedDictionary<String, Preset> {
            defer { extendLifetime(storage) }
            return unsafe OrderedDictionary(storage.presets(of: name).enumerated().map { index, record in unsafe (String(cString: record.name), Preset(record, at: index, of: name, in: storage)) }) {
                first, _ in first
            }
        }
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

    public struct Channel: Encodable, Sendable {
        let listed: Interchange.Channel

        public let property: material_property
        public let sources: [material_property]
        public let limits: ClosedRange<Float>
        public let unformed: SIMD4<Float>

        public var name: String { listed.name }
        public var exchange: String { listed.exchange }
        public var meaning: String { listed.meaning }
        public let unit: parameter_unit
        public var code: String { listed.code }
        public var lanes: Int { Int(property.lanes) }
        public var isColor: Bool { listed.color }

        public func encode(to encoder: any Encoder) throws(any Error) { try listed.encode(to: encoder) }
    }

    @safe final class Storage: Sendable {
        struct Declaration: Sendable {
            fileprivate let index: Int
            let size: Int
            let parameters: OrderedDictionary<String, Parameter>
        }

        let handle: material_library
        let runtime: material_interface
        let queue: (any MTL4CommandQueue)?
        let declarations: OrderedDictionary<String, Declaration>
        let owners: (binary: NativeLibrary, holder: (any Sendable)?)

        @unsafe fileprivate init(
            _ handle: material_library, _ runtime: material_interface, queue: (any MTL4CommandQueue)?, holding owners: (binary: NativeLibrary, holder: (any Sendable)?),
            reading inputs: OrderedDictionary<String, Interchange.Input>
        ) throws(RenderingError) {
            do throws(RenderingError) {
                let declared = try unsafe Self.stages(of: handle, by: runtime).enumerated().map { index, record throws(RenderingError) in
                    let name = unsafe String(cString: record.name)
                    let rows = unsafe UnsafeBufferPointer(start: record.parameters, count: record.parameter_count)
                    let parameters = try unsafe rows.map { row throws(RenderingError) in
                        let parameter = try unsafe Parameter(row, in: name, reading: inputs)
                        return (parameter.id, parameter)
                    }
                    return unsafe (name, Declaration(index: index, size: record.size, parameters: OrderedDictionary(parameters) { first, _ in first }))
                }
                declarations = OrderedDictionary(declared) { first, _ in first }
            } catch {
                unsafe runtime.library_destroy(handle)
                extendLifetime((queue, owners))
                throw error
            }
            unsafe (self.handle, self.runtime, self.queue, self.owners) = (handle, runtime, queue, owners)
        }

        deinit {
            unsafe runtime.library_destroy(handle)
            extendLifetime((queue, owners))
        }

        func stage(_ name: String) -> Stage? {
            defer { extendLifetime(self) }
            return declarations[name].map { declaration in unsafe Stage(Self.stages(of: handle, by: runtime)[declaration.index], taking: declaration.parameters, in: self) }
        }

        func members(along path: some StringProtocol, of stage: String) -> [(parameter: Parameter, indices: [Int])]? {
            let steps = path.split(separator: ".")
            let start: (next: String?, member: (parameter: Parameter, indices: [Int])?) = (stage, nil)
            let members = steps.lazy.reductions(start) { [declarations] state, step in
                let parts = step.split { letter in letter == "[" || letter == "]" }
                let parameter = state.next.flatMap { stage in parts.first.flatMap { name in declarations[stage]?.parameters[String(name)] } }
                let indices = parts.dropFirst().map { part in Int(part) ?? -1 }
                return switch parameter {
                case let parameter? where parameter.holds(indices): (parameter.kind == .part || parameter.kind == .rows ? parameter.part : nil, (parameter, indices))
                default: (nil, nil)
                }
            }.dropFirst().prefix { state in state.member != nil }
            let found = Array(members.compactMap(\.member))
            return found.count == steps.count ? found : nil
        }

        @unsafe fileprivate func presets(of stage: String) -> UnsafeBufferPointer<material_preset> {
            let record = unsafe declarations[stage].map { declaration in unsafe Self.stages(of: handle, by: runtime)[declaration.index] }
            return unsafe UnsafeBufferPointer(start: record?.presets, count: record?.preset_count ?? 0)
        }

        @unsafe fileprivate static func stages(of handle: material_library, by runtime: material_interface) -> UnsafeBufferPointer<material_stage> {
            var first: UnsafePointer<material_stage>?
            let count = unsafe runtime.library_stages_read(handle, &first)
            return unsafe UnsafeBufferPointer(start: first, count: count)
        }
    }

    let storage: Storage
    let pictures: PictureCache?
    private let identities = Atomic<UInt64>(0)
    public let stages: OrderedDictionary<String, Stage>
    public let chains: OrderedDictionary<String, Chain>
    public let channels: OrderedDictionary<String, Channel>
    let stored: [Channel]
    let independent: [Channel]
    public let profiles: OrderedDictionary<String, TextureProfile>
    public let deliveries: OrderedDictionary<String, MaterialDelivery>
    package let properties: [material_property: Channel]
    let weights: [material_property: Weight]

    @safe public convenience init(
        folder: URL, queue: (any MTL4CommandQueue)? = nil, archives: URL? = nil, shipped: URL? = nil, script: URL? = nil, keptBytes: UInt64 = 0, memory: scheduling_memory = unsafe scheduling_memory(),
        pictureBytes: Int? = nil, holding owner: (any Sendable)? = nil
    ) throws(RenderingError) {
        let adjacent = folder.appending(component: "lib\(libraryNameForMaterialsLayout).dylib")
        let isAdjacent = FileManager.default.fileExists(atPath: adjacent.path(percentEncoded: false))
        let package = (isAdjacent ? folder : folder.appending(path: "share/\(libraryNameForMaterialsLayout)")).appending(component: libraryNameForMaterialsLayout)
        try self.init(
            binary: isAdjacent ? adjacent : folder.appending(path: "lib/\(adjacent.lastPathComponent)"),
            shaders: [(.file(package.appendingPathExtension("metallib")), .file(package.appendingPathExtension("json")))], queue: queue, archives: archives, shipped: shipped, script: script,
            keptBytes: keptBytes, memory: memory, pictureBytes: pictureBytes, holding: owner)
    }

    @safe public init(
        binary: URL, shaders: [(library: Source, listing: Source)], queue: (any MTL4CommandQueue)? = nil, archives: URL? = nil, shipped: URL? = nil, script: URL? = nil, keptBytes: UInt64 = 0,
        memory: scheduling_memory = unsafe scheduling_memory(), pictureBytes: Int? = nil, holding owner: (any Sendable)? = nil
    ) throws(RenderingError) {
        let (module, runtime) = try [binary].withSecurityScope { () throws(RenderingError) in
            try unsafe NativeLibrary.interface(
                "material", for: .materials, in: [binary.path(percentEncoded: false)], verifier: material_interface_verifier.self, reader: material_interface_reader.self,
                verify: { verify in verify(interfaceDigestForMaterialsLayout) }, read: { table in unsafe table().pointee })
        }
        let listings = try shaders.enumerated().map { entry throws(RenderingError) in try Listing(entry.element.listing, at: entry.offset) }
        pictures = try queue.map { queue throws(RenderingError) in try PictureCache(on: queue.device, bytes: pictureBytes) }
        let inputs = try listings.inputs()
        let storage = try RecordArena.with { arena throws(RenderingError) in
            let path = { (file: URL) in unsafe arena.text(file.path(percentEncoded: false)) }
            let sources = unsafe zip(shaders, listings).map { source, listing in
                let (shader, file): (scheduling_shaders, URL?) =
                    switch source.library {
                    case .file(let url): unsafe (scheduling_shaders(path: path(url), bytes: nil, size: 0), url)
                    case .bytes(let data): unsafe (scheduling_shaders(path: nil, bytes: arena.copy(data), size: data.count), nil)
                    }
                let text = unsafe arena.copy(listing.text).bindMemory(to: CChar.self, capacity: listing.text.count)
                return unsafe (file: file, record: material_source(shaders: shader, listing: text, listing_size: listing.text.count))
            }
            let opening = unsafe scheduling_opening(archives: archives.map(path), shipped: shipped.map(path), script: script.map(path), kept: keptBytes, memory: memory)
            let files = unsafe sources.compactMap { source in unsafe source.file }
            let handle = try unsafe files.withSecurityScope { () throws(RenderingError) in
                defer { extendLifetime((module, owner)) }
                let records = unsafe arena.copy(sources.lazy.map { source in unsafe source.record })
                return try unsafe runtime.made { library, error in unsafe runtime.library_open(queue, records, sources.count, arena.value(opening), library, error) }
            }
            return try unsafe Storage(handle, runtime, queue: queue, holding: (module, owner), reading: inputs)
        }
        var first: UnsafePointer<material_chain>?
        let count = unsafe runtime.library_chains_read(storage.handle, &first)
        let chains = unsafe UnsafeBufferPointer(start: first, count: count).map { record in unsafe Chain(record) }
        let channels = try listings.channels()
        let profiles = try listings.merged("profiles", \.profiles).elements.map { name, rows throws(RenderingError) in
            (name, TextureProfile(name, try rows.map { row throws(RenderingError) in try row.file(naming: channels) }))
        }
        let deliveries = try listings.merged("deliveries", \.deliveries).elements.map { name, row throws(RenderingError) in (name, try MaterialDelivery(row, naming: channels)) }
        weights = try Self.weights(in: listings.merged("weights", \.weights), naming: channels)
        self.storage = storage
        let records = unsafe Storage.stages(of: storage.handle, by: runtime)
        stages = storage.declarations.mapValues { declaration in unsafe Stage(records[declaration.index], taking: declaration.parameters, in: storage) }
        self.chains = OrderedDictionary(chains.map { chain in (chain.name, chain) }) { first, _ in first }
        self.channels = channels
        properties = Dictionary(channels.values.map { channel in (channel.property, channel) }) { first, _ in first }
        let stored = properties.values.filter(\.isStored).sorted { one, other in one.property.rawValue < other.property.rawValue }
        let ends = stored.lazy.reductions(0) { end, channel in max(end, channel.components.upperBound) }
        independent = zip(stored, ends).compactMap { channel, end in channel.components.upperBound > end ? channel : nil }
        self.stored = stored
        self.profiles = OrderedDictionary(uniqueKeysWithValues: profiles)
        self.deliveries = OrderedDictionary(uniqueKeysWithValues: deliveries)
    }

    public var queue: (any MTL4CommandQueue)? { storage.queue }
    public var device: (any MTLDevice)? { queue?.device }
    public var usage: scheduling_usage { withExtendedLifetime(self) { unsafe runtime.library_usage_read(handle) } }

    var imaging: ImagingQueue? { pictures?.imaging }
    var runtime: material_interface { storage.runtime }
    var handle: material_library { unsafe storage.handle }
    var freshIdentity: UInt64 { identities.wrappingAdd(1, ordering: .relaxed).newValue }
    var requiredDevice: any MTLDevice { get throws(RenderingError) { try RenderingError.require(device, or: .unavailable(.commandQueue)) } }

    func require(_ source: MaterialLibrary) throws(RenderingError) {
        try RenderingError.require(source.device === device, .sameDevice)
        try RenderingError.require(source === self, .sameLibrary)
    }

    func require(_ preset: Preset, stage: String) throws(RenderingError) {
        try RenderingError.require(preset.storage === storage, .sameLibrary)
        try RenderingError.require(preset.stage == stage, .unfit, at: stage, stating: "\(preset.title) belongs to \(preset.stage)")
    }

    func resident(_ texture: any MTLTexture) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(texture.device === requiredDevice, .sameDevice)
        return texture
    }

    @unsafe func unretained(_ texture: any MTLTexture) throws(RenderingError) -> Unmanaged<any MTLTexture> { try unsafe .passUnretained(resident(texture)) }
}

extension Sequence<material_property> { var rows: UInt64 { reduce(0) { rows, property in rows | property.rows } } }

extension MaterialLibrary.Parameter {
    fileprivate init(_ record: material_parameter, in stage: String, reading inputs: OrderedDictionary<String, Interchange.Input>) throws(RenderingError) {
        let (name, subject) = unsafe (String(cString: record.name), String(cString: record.subject))
        let place = "\(stage).\(name)"
        func range(_ least: Double, _ most: Double) throws(RenderingError) -> ClosedRange<Double> {
            try RenderingError.require(least <= most, .invalid, at: place, stating: "\(place) lists bounds out of order")
            return least...most
        }
        part = unsafe record.part.map { name in unsafe String(cString: name) }
        (scalar, flags) = unsafe (record.scalar, material_parameter_flags(rawValue: record.flags))
        (offset, lanes, count) = unsafe (Int(record.offset), Int(record.lanes), Int(record.count))
        input = try inputs[place].map { input throws(RenderingError) in (try parameter_unit(input.unit, at: place), input.code ?? "", try range(input.least, input.most)) }
        let cases = unsafe UnsafeBufferPointer(start: record.cases, count: record.case_count).map { held in
            let name = unsafe String(cString: held.name)
            return unsafe RecordParameter.Case(name: name, title: name, meaning: nil, value: Int128(held.value))
        }
        listed = try unsafe RecordParameter(
            name: name, title: String(cString: record.title), meaning: String(cString: record.meaning), subject: subject.isEmpty ? nil : subject, kind: RecordParameter.Kind(record.kind),
            unit: record.unit, code: String(cString: record.code), isWhole: scalar != .float32 && scalar != .float16, isSeed: flags.contains(.seed), limits: range(record.least, record.most),
            usual: range(record.usual_least, record.usual_most), cases: cases, mask: flags.contains(.combined) ? cases.mask : nil)
    }

    fileprivate func holds(_ indices: [Int]) -> Bool {
        let rows: Int? =
            switch (listed.kind, count) {
            case (.rows, _): Int.max
            case (_, 1...): count
            default: nil
            }
        let sizes: [Int] = [rows, lanes > 1 ? lanes : nil].compactMap(\.self)
        return indices.count <= sizes.count && zip(indices, sizes).allSatisfy { index, size in (0..<size).contains(index) }
    }
}

extension parameter_unit {
    init(_ number: UInt32, at place: String) throws(RenderingError) {
        self = try RenderingError.require(Self(rawValue: number), or: .refused(.init(.unknown, at: place, stating: "\(place) names an unknown unit \(number)")))
    }
}

extension MaterialLibrary.Preset {
    @unsafe fileprivate init(_ preset: material_preset, at index: Int, of stage: String, in storage: MaterialLibrary.Storage) {
        let node = unsafe preset.node.pointee
        title = unsafe String(cString: preset.title)
        family = unsafe String(cString: preset.family)
        synonyms = unsafe texts(preset.synonyms, preset.synonym_count)
        source = unsafe preset.source.map { text in unsafe String(cString: text) }
        entries = unsafe node.listed.map { entry in unsafe MaterialDesign.Entry(entry) }
        (self.stage, self.storage, self.index) = (stage, storage, index)
    }
}

extension MaterialLibrary.Stage {
    @unsafe fileprivate init(_ record: material_stage, taking parameters: OrderedDictionary<String, MaterialLibrary.Parameter>, in storage: MaterialLibrary.Storage) {
        name = unsafe String(cString: record.name)
        title = unsafe String(cString: record.title)
        meaning = unsafe String(cString: record.meaning)
        family = unsafe String(cString: record.family)
        subject = unsafe String(cString: record.subject)
        synonyms = unsafe texts(record.synonyms, record.synonym_count)
        (size, role, surfaces, lanes, width) = unsafe (record.size, record.role, Int(record.surfaces), Int(record.lanes), record.width)
        (self.parameters, self.storage) = (parameters, storage)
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECORDS]

extension RecordArena {
    @unsafe func lowered<Value: LibraryRecord>(_ value: Value?, in library: MaterialLibrary) throws(RenderingError) -> UnsafePointer<Value.Record>? {
        try unsafe stored(value.map { value throws(RenderingError) in try unsafe value.record(in: library, arena: self) })
    }

    @unsafe func lowered<Value: LibraryRecord>(_ values: [Value], in library: MaterialLibrary) throws(RenderingError) -> (first: UnsafePointer<Value.Record>, count: Int) {
        let records = try values.map { value throws(RenderingError) in try unsafe value.record(in: library, arena: self) }
        return unsafe (copy(records), records.count)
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

@unsafe private func texts(_ first: UnsafePointer<UnsafePointer<CChar>>?, _ count: Int) -> [String] {
    unsafe UnsafeBufferPointer(start: first, count: count).map { text in unsafe String(cString: text) }
}

// --- [DIAGNOSTICS]

extension material_interface {
    @unsafe func settled(_ call: (UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> scheduling_status) throws(RenderingError) {
        try unsafe RenderingError.settling(call) { status, error in
            defer { unsafe error_destroy(error) }
            return unsafe RenderingError(status, error_read(error))
        }
    }

    @unsafe func made<Handle>(_ call: (UnsafeMutablePointer<Handle?>, UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> scheduling_status) throws(RenderingError) -> Handle {
        try unsafe RenderingError.made(.materials) { made throws(RenderingError) in try unsafe settled { error in unsafe call(made, error) } }
    }
}

extension RenderingError {
    @unsafe init(_ status: scheduling_status, _ error: material_diagnostic) {
        let (message, stated) = unsafe (String(cString: error.message), String(cString: error.place))
        let (reason, value): (Refusal.Reason?, Double?) =
            switch unsafe error.refusal {
            case .malformed: (.malformed, nil)
            case .absent: (.absent, nil)
            case .unknown: (.unknown, nil)
            case .unfit: (.unfit, nil)
            case .outside: unsafe (error.least <= error.most ? .outside(error.least...error.most) : .invalid, error.value)
            case .repeated: (.repeated, nil)
            case .circular: (.circular, nil)
            case .approved: unsafe (.approved, error.value)
            case .none: (Refusal.Reason(status), nil)
            }
        let row = unsafe error.row == 0 ? nil : Int(error.row) - 1
        let index = row.map { row in "[\(row)]" } ?? ""
        let place = stated.isEmpty || stated.hasSuffix(index) ? stated : stated + index
        let failure = NSError(domain: "Materials", code: Int(status.rawValue), userInfo: message.isEmpty ? [:] : [NSLocalizedDescriptionKey: message])
        self = reason.map { reason in .refused(Refusal(reason, at: place.isEmpty ? nil : place, row: row, value: value, stating: message)) } ?? .operationFailed(status, failure)
    }
}
