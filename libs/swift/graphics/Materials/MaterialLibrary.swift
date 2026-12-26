public import Foundation
public import MaterialsLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@safe public final class MaterialLibrary: Sendable {
    public struct Parameter: Sendable {
        public let path: String
        public let meaning: String
        public let unit: String
        public let scalar: MaterialScalar
        public let offset: Int
        public let lanes: Int
        public let limits: ClosedRange<Float>
        public let usual: ClosedRange<Float>
        public let cases: [String: UInt32]
        public let isColor: Bool

        var bytes: Range<Int> { offset..<(offset + lanes * Int(material_scalar_size(scalar))) }
    }

    public struct Preset: Sendable {
        public let record: Data
        public let entries: [String: String]
        public let source: String?
    }

    public struct Stage: Sendable {
        public let name: String
        public let size: Int
        public let role: MaterialRole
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
        public let property: MaterialProperty
        public let lanes: Int
        public let isColor: Bool
        public let limits: ClosedRange<Float>
        public let unformed: SIMD4<Float>
    }

    private static let name = "rasm-material-shaders"

    private let binary: NativeLibrary
    let runtime: MaterialInterface
    let handle: MaterialHandle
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
        let module =
            switch NativeLibrary(binary.path(percentEncoded: false), keepLoaded: true) {
            case let module?: module
            case nil: throw RenderingError.unavailable(.materials)
            }
        let read = unsafe module.symbol("material_interface_read", as: (@convention(c) () -> UnsafePointer<MaterialInterface>).self)
        let runtime =
            switch read?() {
            case let table? where unsafe table.pointee.digest == materialsLayoutInterfaceDigest: unsafe table.pointee
            case nil, .some: throw RenderingError.unavailable(.materials)
            }
        let arena = Arena()
        defer { withExtendedLifetime((arena, device, module)) {} }
        let sources = try unsafe shaders.map { source throws(RenderingError) in
            let text = try RenderingError.bridging(as: { .libraryNotFound(source.listing, $0) }) { try Data(contentsOf: source.listing) }
            return unsafe MaterialShaders(
                path: arena.copy(source.library.path(percentEncoded: false).utf8CString), bytes: nil, size: 0, listing: UnsafeRawPointer(arena.copy(text)).assumingMemoryBound(to: CChar.self),
                listingSize: text.count)
        }
        let kept = archives?.path(percentEncoded: false)
        let handle = try unsafe runtime.made { library, error in
            unsafe runtime.libraryOpen(materialsLayoutInterfaceDigest, Unmanaged.passUnretained(device as AnyObject).toOpaque(), arena.copy(sources), sources.count, kept, library, error)
        }
        self.binary = module
        self.runtime = runtime
        self.handle = unsafe MaterialHandle(handle)
        self.device = device
        stages = unsafe Self.listed { records in unsafe runtime.libraryStagesRead(handle, records) }
        parts = unsafe Self.listed { records in unsafe runtime.libraryPartsRead(handle, records) }
        var listed: UnsafePointer<MaterialChannel>?
        let count = unsafe runtime.libraryChannelsRead(handle, &listed)
        channels = unsafe Dictionary(uniqueKeysWithValues: UnsafeBufferPointer(start: listed, count: count).map { record in unsafe (String(cString: record.name), Channel(record)) })
    }

    deinit { unsafe runtime.libraryDestroy(handle.raw) }

    private static func listed(_ read: (UnsafeMutablePointer<UnsafePointer<MaterialStage>?>) -> Int) -> [String: Stage] {
        var records: UnsafePointer<MaterialStage>?
        let count = unsafe read(&records)
        return unsafe Dictionary(uniqueKeysWithValues: UnsafeBufferPointer(start: records, count: count).map { record in unsafe (String(cString: record.name), Stage(record)) })
    }

    public var usage: MaterialUsage { get throws(RenderingError) { try unsafe runtime.libraryUsageRead(handle.pointer) } }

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
    fileprivate init(_ record: MaterialParameter) {
        path = unsafe String(cString: record.path)
        meaning = unsafe String(cString: record.meaning)
        unit = unsafe String(cString: record.code)
        (scalar, offset, lanes) = unsafe (record.scalar, Int(record.offset), Int(record.lanes))
        limits = unsafe record.least...max(record.least, record.most)
        usual = unsafe record.usualLeast...max(record.usualLeast, record.usualMost)
        cases = unsafe Dictionary(uniqueKeysWithValues: UnsafeBufferPointer(start: record.cases, count: record.caseCount).map { held in unsafe (String(cString: held.name), held.value) })
        isColor = unsafe record.color != 0
    }
}

extension MaterialLibrary.Stage {
    fileprivate init(_ record: MaterialStage) {
        name = unsafe String(cString: record.name)
        (size, role, surfaces, width) = unsafe (record.size, record.role, Int(record.surfaces), record.width)
        presets = unsafe Dictionary(
            uniqueKeysWithValues: UnsafeBufferPointer(start: record.presets, count: record.presetCount).map { preset in
                let entries = unsafe UnsafeBufferPointer(start: preset.entries, count: preset.entryCount).map { entry in unsafe (String(cString: entry.place), String(cString: entry.name)) }
                return unsafe (
                    String(cString: preset.name),
                    MaterialLibrary.Preset(
                        record: Data(bytes: preset.record, count: record.size), entries: Dictionary(uniqueKeysWithValues: entries), source: preset.source.map { unsafe String(cString: $0) })
                )
            })
        parameters = unsafe Dictionary(
            uniqueKeysWithValues: UnsafeBufferPointer(start: record.parameters, count: record.parameterCount).map { control in
                unsafe (String(cString: control.path), MaterialLibrary.Parameter(control))
            })
        parts = unsafe Dictionary(
            uniqueKeysWithValues: UnsafeBufferPointer(start: record.members, count: record.memberCount).map { member in
                unsafe (String(cString: member.path), (part: String(cString: member.part), offset: Int(member.offset)))
            })
    }
}

extension MaterialLibrary.Channel {
    fileprivate init(_ record: MaterialChannel) {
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

    @unsafe func copy<Elements: Collection>(_ elements: Elements) -> UnsafePointer<Elements.Element> where Elements.Element: BitwiseCopyable {
        let capacity = max(elements.count, 1)
        let first = UnsafeMutablePointer<Elements.Element>.allocate(capacity: capacity)
        let stored = unsafe UnsafeMutableBufferPointer(start: first, count: capacity)
        _ = unsafe stored.initialize(fromContentsOf: elements)
        unsafe held.append(UnsafeMutableRawBufferPointer(stored))
        return unsafe UnsafePointer(first)
    }

    @unsafe func stored<Value: BitwiseCopyable>(_ value: Value?) -> UnsafePointer<Value>? { unsafe value.map { held in unsafe copy(CollectionOfOne(held)) } }

    deinit { unsafe held.forEach { buffer in unsafe buffer.deallocate() } }
}

@safe struct MaterialHandle: Sendable {
    private let address: UInt

    @unsafe init(_ pointer: OpaquePointer) { address = UInt(bitPattern: pointer) }

    @unsafe var raw: OpaquePointer? { unsafe OpaquePointer(bitPattern: address) }

    @unsafe var pointer: OpaquePointer {
        get throws(RenderingError) {
            switch unsafe raw {
            case let handle?: unsafe handle
            case nil: throw .unavailable(.materials)
            }
        }
    }
}

extension MaterialInterface {
    @unsafe func settled(_ call: (UnsafeMutablePointer<OpaquePointer?>) throws(RenderingError) -> MaterialStatus) throws(RenderingError) {
        var error: OpaquePointer?
        defer { unsafe errorDestroy(error) }
        let status = try unsafe call(&error)
        switch status {
        case .done: ()
        default:
            let (text, spot) = unsafe (String(cString: errorMessageRead(error)), String(cString: errorPlaceRead(error)))
            let details = [NSLocalizedDescriptionKey: text].merging(spot.isEmpty ? [:] : [NSLocalizedFailureReasonErrorKey: spot]) { stated, _ in stated }
            throw .renderFailed(NSError(domain: "Materials", code: Int(status.rawValue), userInfo: details))
        }
    }

    @unsafe func made(_ call: (UnsafeMutablePointer<OpaquePointer?>, UnsafeMutablePointer<OpaquePointer?>) throws(RenderingError) -> MaterialStatus) throws(RenderingError) -> OpaquePointer {
        var value: OpaquePointer?
        try unsafe settled { error throws(RenderingError) in try unsafe call(&value, error) }
        return switch unsafe value {
        case let handle?: unsafe handle
        case nil: throw .unavailable(.materials)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@unsafe func opaque(_ resource: any MTLResource) -> UnsafeMutableRawPointer { unsafe Unmanaged.passUnretained(resource as AnyObject).toOpaque() }
