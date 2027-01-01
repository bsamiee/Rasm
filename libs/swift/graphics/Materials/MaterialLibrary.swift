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
internal import ShadingLayout
internal import Synchronization

private import struct os.OSAllocatedUnfairLock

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

    fileprivate final class Access: Sendable {
        private let resources: [URL]

        init(_ files: URL?...) { resources = files.compacted().filter { file in file.startAccessingSecurityScopedResource() } }

        deinit { resources.forEach { file in file.stopAccessingSecurityScopedResource() } }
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
        private let position: (stage: Int, preset: Int)

        @unsafe var record: material_preset { unsafe storage.readingPresets(at: position.stage) { rows in unsafe rows[position.preset] } }

        public var bytes: RawSpan {
            @_lifetime(borrow self) borrowing get {
                let node = unsafe record.node.pointee
                return unsafe _overrideLifetime(RawSpan(_unsafeStart: node.record, byteCount: node.size), borrowing: self)
            }
        }

        @unsafe public func withUnsafeBytes<Value, Failure: Error>(_ read: (UnsafeRawBufferPointer) throws(Failure) -> Value) throws(Failure) -> Value { try bytes.withUnsafeBytes(read) }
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
        private let index: Int
        private let catalog: OSAllocatedUnfairLock<OrderedDictionary<String, Preset>?>?

        public var presets: OrderedDictionary<String, Preset> {
            catalog?.withLock { [storage, index, name] held in
                held.cached {
                    unsafe storage.readingPresets(at: index) { records in
                        unsafe OrderedDictionary(records.enumerated().lazy.map { offset, record in unsafe (String(cString: record.name), Preset(record, at: (index, offset), of: name, in: storage)) })
                        { first, _ in first }
                    }
                }
            } ?? [:]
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

        private nonisolated(unsafe) static let member = /(?<name>[^.\[\]]+)(?:\[(?<first>[0-9]+)\])?(?:\[(?<second>[0-9]+)\])?/

        let handle: material_library
        let runtime: material_interface
        let queue: (any MTL4CommandQueue)?
        let declarations: OrderedDictionary<String, Declaration>
        let owners: (binary: NativeLibrary, holder: (any Sendable)?)
        private let access: Access

        @unsafe fileprivate init(
            _ handle: material_library, _ runtime: material_interface, queue: (any MTL4CommandQueue)?, holding owners: (binary: NativeLibrary, holder: (any Sendable)?), access: Access,
            stages: UnsafeBufferPointer<material_stage>, reading inputs: OrderedDictionary<String, Interchange.Input>
        ) throws(RenderingError) {
            do throws(RenderingError) {
                let declared = try unsafe stages.enumerated().map { index, record throws(RenderingError) in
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
                extendLifetime((queue, owners, access))
                throw error
            }
            unsafe (self.handle, self.runtime, self.queue, self.owners, self.access) = (handle, runtime, queue, owners, access)
        }

        deinit {
            unsafe runtime.library_destroy(handle)
            extendLifetime((queue, owners, access))
        }

        func stage(_ name: String) -> Stage? {
            defer { extendLifetime(self) }
            return declarations[name].map { declaration in unsafe Stage(runtime.stages(of: handle)[declaration.index], taking: declaration, in: self) }
        }

        func members(along path: some StringProtocol, of stage: String) -> [(parameter: Parameter, indices: [Int])]? {
            let steps = String(path).split(separator: ".", omittingEmptySubsequences: path.isEmpty)
            let start: (next: Declaration?, member: (parameter: Parameter, indices: [Int])?) = (declarations[stage], nil)
            let members = steps.lazy.reductions(start) { [declarations] state, step in
                let token = unsafe step.wholeMatch(of: Self.member)?.output
                let parameter = token.flatMap { token in state.next?.parameters[String(token.name)] }
                switch (parameter, parameter?.indices(token?.first, token?.second)) {
                case (let parameter?, let indices?):
                    let nested = indices.isEmpty ? parameter.kind == .part && parameter.count == 0 : parameter.kind == .part || parameter.kind == .rows
                    return (nested ? parameter.part.flatMap { name in declarations[name] } : nil, (parameter, indices))
                default: return (nil, nil)
                }
            }.dropFirst().prefix { state in state.member != nil }
            let found = Array(members.compactMap(\.member))
            return start.next != nil && found.count == steps.count ? found : nil
        }

        @unsafe fileprivate func readingPresets<Value>(at index: Int, _ read: (UnsafeBufferPointer<material_preset>) -> Value) -> Value {
            defer { extendLifetime(self) }
            let record = unsafe runtime.stages(of: handle)[index]
            return unsafe read(UnsafeBufferPointer(start: record.presets, count: record.preset_count))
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
    public let openPbr: TextureProfile
    public let deliveries: OrderedDictionary<String, MaterialDelivery>
    public let properties: [material_property: Channel]
    let weights: [material_property: Weight]

    @safe public convenience init(
        folder: URL, queue: (any MTL4CommandQueue)? = nil, archives: URL? = nil, shipped: URL? = nil, script: URL? = nil, keptBytes: UInt64 = 0, memory: scheduling_memory = unsafe scheduling_memory(),
        pictureBytes: Int? = nil, holding owner: (any Sendable)? = nil
    ) throws(RenderingError) {
        let access = Access(folder)
        defer { extendLifetime(access) }
        let adjacent = folder.appending(component: "lib\(libraryNameForMaterialsLayout).dylib")
        let isAdjacent = try RenderingError.bridging(as: { .libraryNotFound(adjacent, $0) }, { try adjacent.status() }) != nil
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
        let (storage, stages) = try RecordArena.with { arena throws(RenderingError) in
            let path = { (file: URL) in unsafe arena.text(file.path(percentEncoded: false)) }
            var files: [URL] = []
            let records = unsafe zip(shaders, listings).map { source, listing in
                let shader: scheduling_shaders
                switch source.library {
                case .file(let url):
                    files.append(url)
                    unsafe shader = scheduling_shaders(path: path(url), bytes: nil, size: 0)
                case .bytes(let data): unsafe shader = scheduling_shaders(path: nil, bytes: arena.copy(data), size: data.count)
                }
                let text = unsafe arena.copy(listing.text).bindMemory(to: CChar.self, capacity: listing.text.count)
                return unsafe material_source(shaders: shader, listing: text, listing_size: listing.text.count)
            }
            var opening = unsafe scheduling_opening(archives: archives.map(path), shipped: shipped.map(path), script: script.map(path), kept: keptBytes, memory: memory)
            let access = Access(archives, shipped, script)
            let handle: material_library = try unsafe files.withSecurityScope { () throws(RenderingError) in
                defer { extendLifetime((module, owner, access)) }
                return try unsafe RenderingError.made(.materials) { library throws(RenderingError) in
                    try unsafe runtime.settled(on: nil) { error in unsafe runtime.library_open(queue, records, records.count, &opening, library, error) }
                }
            }
            let native = unsafe runtime.stages(of: handle)
            let storage = try unsafe Storage(handle, runtime, queue: queue, holding: (module, owner), access: access, stages: native, reading: inputs)
            let stages = storage.declarations.mapValues { declaration in unsafe Stage(native[declaration.index], taking: declaration, in: storage) }
            return (storage, stages)
        }
        var first: UnsafePointer<material_chain>?
        let count = unsafe runtime.library_chains_read(storage.handle, &first)
        chains = unsafe OrderedDictionary(
            UnsafeBufferPointer(start: first, count: count).lazy.map { record in
                let chain = unsafe Chain(record)
                return (chain.name, chain)
            }
        ) { first, _ in first }
        let channels = try listings.channels()
        let profiles = try listings.merged("profiles", \.profiles).elements.map { name, rows throws(RenderingError) in
            (name, TextureProfile(name, try rows.map { row throws(RenderingError) in try row.file(naming: channels) }))
        }
        let deliveries = try listings.merged("deliveries", \.deliveries).elements.map { name, row throws(RenderingError) in (name, try MaterialDelivery(row, naming: channels)) }
        weights = try Self.weights(in: listings.merged("weights", \.weights), naming: channels)
        self.storage = storage
        self.stages = stages
        self.channels = channels
        properties = Dictionary(channels.values.lazy.map { channel in (channel.property, channel) }) { first, _ in first }
        let stored = properties.values.filter(\.isStored).sorted { one, other in one.property.rawValue < other.property.rawValue }
        let ends = stored.lazy.reductions(0) { end, channel in max(end, channel.components.upperBound) }
        independent = zip(stored, ends).compactMap { channel, end in channel.components.upperBound > end ? channel : nil }
        self.stored = stored
        self.profiles = OrderedDictionary(uniqueKeysWithValues: profiles)
        self.deliveries = OrderedDictionary(uniqueKeysWithValues: deliveries)
        openPbr = TextureProfile(openPbr: self.deliveries[MaterialFormat.materialX.rawValue], properties: properties)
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

    fileprivate func indices(_ first: Substring?, _ second: Substring?) -> [Int]? {
        let rows = listed.kind == .rows && count == 0 ? Int(field_rows_limit) : count
        let width = lanes > 1 ? lanes : 0
        return switch (first, second) {
        case (nil, nil): []
        case (let index?, nil): Int(index).flatMap { index in index < (rows > 0 ? rows : width) ? [index] : nil }
        case (let row?, let lane?): Int(row).flatMap { row in Int(lane).flatMap { lane in row < rows && lane < width ? [row, lane] : nil } }
        case (nil, .some): nil
        }
    }
}

extension parameter_unit {
    init(_ number: UInt32, at place: String) throws(RenderingError) {
        self = try RenderingError.require(Self(rawValue: number), or: .refused(.init(.unknown, at: place, stating: "\(place) names an unknown unit \(number)")))
    }
}

extension MaterialLibrary.Preset {
    @unsafe fileprivate init(_ preset: material_preset, at position: (stage: Int, preset: Int), of stage: String, in storage: MaterialLibrary.Storage) {
        let node = unsafe preset.node.pointee
        title = unsafe String(cString: preset.title)
        family = unsafe String(cString: preset.family)
        synonyms = unsafe texts(preset.synonyms, preset.synonym_count)
        source = unsafe preset.source.map { text in unsafe String(cString: text) }
        entries = unsafe node.listed.map { entry in unsafe MaterialDesign.Entry(entry) }
        (self.stage, self.storage, self.position) = (stage, storage, position)
    }
}

extension MaterialLibrary.Stage {
    @unsafe fileprivate init(_ record: material_stage, taking declaration: MaterialLibrary.Storage.Declaration, in storage: MaterialLibrary.Storage) {
        name = unsafe String(cString: record.name)
        title = unsafe String(cString: record.title)
        meaning = unsafe String(cString: record.meaning)
        family = unsafe String(cString: record.family)
        subject = unsafe String(cString: record.subject)
        synonyms = unsafe texts(record.synonyms, record.synonym_count)
        (size, role, surfaces, lanes, width) = unsafe (record.size, record.role, Int(record.surfaces), Int(record.lanes), record.width)
        (parameters, index, self.storage) = (declaration.parameters, declaration.index, storage)
        catalog = unsafe record.preset_count == 0 ? nil : OSAllocatedUnfairLock(initialState: nil)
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

extension material_interface {
    @unsafe fileprivate func stages(of library: material_library) -> UnsafeBufferPointer<material_stage> {
        var first: UnsafePointer<material_stage>?
        let count = unsafe library_stages_read(library, &first)
        return unsafe UnsafeBufferPointer(start: first, count: count)
    }

    // --- [DIAGNOSTICS] -----------------------------------------------------------------

    @unsafe fileprivate func settled(on queue: (any MTL4CommandQueue)?, _ call: (UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> scheduling_status) throws(RenderingError) {
        try unsafe RenderingError.settling(call) { status, error in
            defer { unsafe error_destroy(error) }
            let native = queue.map { _ in unsafe Unmanaged<NSError>.fromOpaque(error).takeUnretainedValue() }
            return unsafe RenderingError(status, error_read(error), native: native)
        }
    }
}

extension MaterialLibrary {
    @unsafe func settled(_ call: (UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> scheduling_status) throws(RenderingError) {
        defer { extendLifetime(self) }
        try unsafe runtime.settled(on: queue, call)
    }

    @unsafe func made<Handle>(_ call: (UnsafeMutablePointer<Handle?>, UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> scheduling_status) throws(RenderingError) -> Handle {
        try unsafe RenderingError.made(.materials) { made throws(RenderingError) in try unsafe settled { error in unsafe call(made, error) } }
    }
}

extension RenderingError {
    @unsafe fileprivate init(_ status: scheduling_status, _ error: material_diagnostic, native: NSError?) {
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
            case .none: (native?.underlyingErrors.isEmpty == false ? nil : Refusal.Reason(status), nil)
            }
        let row = unsafe error.row == 0 ? nil : Int(error.row) - 1
        let index = row.map { row in "[\(row)]" } ?? ""
        let place = stated.isEmpty || stated.hasSuffix(index) ? stated : stated + index
        self =
            reason.map { reason in .refused(Refusal(reason, at: place.isEmpty ? nil : place, row: row, value: value, stating: message)) }
            ?? .operationFailed(status, native ?? NSError(domain: "Materials", code: Int(status.rawValue), userInfo: message.isEmpty ? [:] : [NSLocalizedDescriptionKey: message]))
    }
}
