internal import Darwin
public import Foundation
public import MaterialsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SchedulingLayout
internal import ShadingLayout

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
    }

    public struct Preset: Sendable {
        public let record: Data
        public let entries: [String: String]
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

    private static let names = (binary: "librasm-material-shaders.dylib", shaders: "rasm-material-shaders.metallib", listing: "rasm-material-shaders.json")

    let runtime: Runtime
    let address: UInt
    public let device: any MTLDevice
    public let stages: [String: Stage]
    public let parts: [String: Stage]
    public let channels: [String: Channel]

    public convenience init(folder: URL, device: any MTLDevice, archives: URL? = nil) throws(RenderingError) {
        try self.init(
            binary: folder.appending(component: Self.names.binary), shaders: [(folder.appending(component: Self.names.shaders), folder.appending(component: Self.names.listing))], device: device,
            archives: archives)
    }

    public init(binary: URL, shaders: [(library: URL, listing: URL)], device: any MTLDevice, archives: URL? = nil) throws(RenderingError) {
        let runtime = try Runtime(binary)
        let arena = Arena()
        let sources = try unsafe shaders.map { source throws(RenderingError) in
            let text = try RenderingError.bridging(as: { .libraryNotFound(source.listing, $0) }) { try Data(contentsOf: source.listing) }
            return unsafe MaterialShaders(
                path: arena.copy(source.library.path(percentEncoded: false).utf8CString), bytes: nil, size: 0, listing: UnsafeRawPointer(arena.copy(text)).assumingMemoryBound(to: CChar.self),
                listingSize: text.count)
        }
        let kept = archives?.path(percentEncoded: false)
        let opened = try unsafe runtime.made { library, error in
            unsafe runtime.open(materialsLayoutInterfaceDigest, Unmanaged.passUnretained(device as AnyObject).toOpaque(), arena.copy(sources), sources.count, kept, library, error)
        }
        let handle = unsafe OpaquePointer(bitPattern: opened)
        withExtendedLifetime(arena) {}
        self.runtime = runtime
        self.address = opened
        self.device = device
        stages = unsafe Self.listed { records in unsafe runtime.stages(handle, records) }
        parts = unsafe Self.listed { records in unsafe runtime.parts(handle, records) }
        var listed: UnsafePointer<MaterialChannel>?
        let count = unsafe runtime.channels(handle, &listed)
        channels = unsafe Dictionary(uniqueKeysWithValues: UnsafeBufferPointer(start: listed, count: count).map { record in unsafe (String(cString: record.name), Channel(record)) })
    }

    deinit { unsafe runtime.close(OpaquePointer(bitPattern: address)) }

    private static func listed(_ read: (UnsafeMutablePointer<UnsafePointer<MaterialStage>?>) -> Int) -> [String: Stage] {
        var records: UnsafePointer<MaterialStage>?
        let count = unsafe read(&records)
        return unsafe Dictionary(uniqueKeysWithValues: UnsafeBufferPointer(start: records, count: count).map { record in unsafe (String(cString: record.name), Stage(record)) })
    }

    public var usage: MaterialUsage { unsafe runtime.usage(OpaquePointer(bitPattern: address)) }

    public func material(_ stage: String, _ preset: String? = nil, varying: [Material.Control] = []) throws(RenderingError) -> Material {
        let listed = stages[stage]
        let held = preset.map { name in listed?.presets[name] }
        switch (listed, held) {
        case (nil, _): throw .functionNotFound([stage])
        case (_, .some(nil)): throw .functionNotFound([[stage, preset].compactMap(\.self).joined(separator: ".")])
        case (.some, .some(let held?)): return Material(nodes: [Material.Node(stage, held.record, varying: varying, before: 0, base: preset, entries: held.entries)])
        case (let listed?, nil): return Material(nodes: [Material.Node(stage, Data(count: listed.size), varying: varying, before: 0)])
        }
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
                return unsafe (String(cString: preset.name), MaterialLibrary.Preset(record: Data(bytes: preset.record, count: record.size), entries: Dictionary(uniqueKeysWithValues: entries)))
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

@safe final class Runtime: Sendable {
    private let handle: UInt
    private let message: @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>
    private let place: @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>
    private let release: @convention(c) (OpaquePointer?) -> Void
    let open:
        @convention(c) (UInt64, UnsafeMutableRawPointer, UnsafePointer<MaterialShaders>, Int, UnsafePointer<CChar>?, UnsafeMutablePointer<OpaquePointer?>, UnsafeMutablePointer<OpaquePointer?>?) ->
            MaterialStatus
    let stages: @convention(c) (OpaquePointer?, UnsafeMutablePointer<UnsafePointer<MaterialStage>?>) -> Int
    let parts: @convention(c) (OpaquePointer?, UnsafeMutablePointer<UnsafePointer<MaterialStage>?>) -> Int
    let channels: @convention(c) (OpaquePointer?, UnsafeMutablePointer<UnsafePointer<MaterialChannel>?>) -> Int
    let usage: @convention(c) (OpaquePointer?) -> MaterialUsage
    let close: @convention(c) (OpaquePointer?) -> Void

    let read: @convention(c) (OpaquePointer?, UnsafePointer<CChar>, Int, UnsafeMutablePointer<OpaquePointer?>, UnsafeMutablePointer<OpaquePointer?>?) -> MaterialStatus
    let design:
        @convention(c) (OpaquePointer?, UnsafePointer<MaterialGraph>, UnsafePointer<MaterialImage>?, Int, UnsafeMutablePointer<OpaquePointer?>, UnsafeMutablePointer<OpaquePointer?>?) -> MaterialStatus
    let edit: @convention(c) (OpaquePointer?, UnsafePointer<CChar>, UnsafePointer<CChar>?, UnsafeMutablePointer<OpaquePointer?>, UnsafeMutablePointer<OpaquePointer?>?) -> MaterialStatus
    let graph: @convention(c) (OpaquePointer?) -> UnsafePointer<MaterialGraph>
    let text: @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>
    let node: @convention(c) (OpaquePointer?, Int) -> UnsafePointer<CChar>
    let images: @convention(c) (OpaquePointer?, UnsafeMutablePointer<UnsafePointer<MaterialImage>?>) -> Int
    let picture: @convention(c) (OpaquePointer?, Int, UnsafeMutableRawPointer?) -> Void
    let drop: @convention(c) (OpaquePointer?) -> Void

    let create: @convention(c) (OpaquePointer?, UnsafePointer<MaterialGraph>, UnsafeMutablePointer<OpaquePointer?>, UnsafeMutablePointer<OpaquePointer?>?) -> MaterialStatus
    let bake: @convention(c) (OpaquePointer?, UnsafePointer<MaterialBake>, UnsafeMutablePointer<OpaquePointer?>?) -> MaterialStatus
    let encode: @convention(c) (OpaquePointer?, UnsafeMutableRawPointer, UnsafePointer<MaterialBake>, UnsafeMutablePointer<OpaquePointer?>?) -> MaterialStatus
    let sample: @convention(c) (OpaquePointer?, UnsafePointer<PackedFloat3>, Int, Float, MaterialProperty, UnsafeMutablePointer<SIMD4<Float>>, UnsafeMutablePointer<OpaquePointer?>?) -> MaterialStatus
    let discard: @convention(c) (OpaquePointer?) -> Void

    let furnish: @convention(c) (OpaquePointer?, UnsafePointer<MaterialLighting>?, UnsafeMutablePointer<OpaquePointer?>, UnsafeMutablePointer<OpaquePointer?>?) -> MaterialStatus
    let clear: @convention(c) (OpaquePointer?) -> Void
    let raise: @convention(c) (OpaquePointer?, UnsafePointer<MaterialBody>, UnsafeMutablePointer<OpaquePointer?>, UnsafeMutablePointer<OpaquePointer?>?) -> MaterialStatus
    let light: @convention(c) (OpaquePointer?, OpaquePointer?, UnsafePointer<MaterialShot>, UnsafePointer<MaterialPicture>, scheduling_pace, UnsafeMutablePointer<OpaquePointer?>?) -> MaterialStatus
    let shows: @convention(c) (UnsafeMutableRawPointer) -> Bool
    let show: @convention(c) (OpaquePointer?, OpaquePointer?, UnsafePointer<MaterialShot>, UnsafeMutableRawPointer, Float, scheduling_pace, UnsafeMutablePointer<OpaquePointer?>?) -> MaterialStatus
    let spread:
        @convention(c) (OpaquePointer?, UnsafePointer<MaterialMaps>, OpaquePointer?, UnsafePointer<MaterialShot>, UnsafeMutableRawPointer, scheduling_pace, UnsafeMutablePointer<OpaquePointer?>?) ->
            MaterialStatus
    let lower: @convention(c) (OpaquePointer?) -> Void
    let aim: @convention(c) (PackedFloat3, PackedFloat3, Float, Float, Float) -> MaterialCamera
    let preview:
        @convention(c) (UnsafePointer<MaterialSheetLayer>, Int, UnsafePointer<MaterialSheet>?, OpaquePointer?, UnsafeMutableRawPointer, UnsafeMutablePointer<OpaquePointer?>?) -> MaterialStatus

    init(_ library: URL) throws(RenderingError) {
        func found(_ address: UnsafeMutableRawPointer?, or failure: @autoclosure () -> RenderingError) throws(RenderingError) -> UnsafeMutableRawPointer {
            switch unsafe address {
            case let address?: unsafe address
            case nil: throw failure()
            }
        }
        let opened = try unsafe found(dlopen(library.path(percentEncoded: false), RTLD_NOW | RTLD_LOCAL | RTLD_FIRST), or: .unavailable(.materials))
        func symbol<Function>(_ name: String) throws(RenderingError) -> Function { try unsafe unsafeBitCast(found(dlsym(opened, name), or: .functionNotFound([name])), to: Function.self) }
        self.handle = UInt(bitPattern: opened)
        unsafe self.message = try symbol("material_error_message_read")
        unsafe self.place = try symbol("material_error_place_read")
        unsafe self.release = try symbol("material_error_destroy")
        unsafe self.open = try symbol("material_library_open")
        unsafe self.stages = try symbol("material_library_stages_read")
        unsafe self.parts = try symbol("material_library_parts_read")
        unsafe self.channels = try symbol("material_library_channels_read")
        unsafe self.usage = try symbol("material_library_usage_read")
        unsafe self.close = try symbol("material_library_destroy")
        unsafe self.read = try symbol("material_design_read")
        unsafe self.design = try symbol("material_design_create")
        unsafe self.edit = try symbol("material_design_edit")
        unsafe self.graph = try symbol("material_design_graph_read")
        unsafe self.text = try symbol("material_design_text_read")
        unsafe self.node = try symbol("material_design_place_read")
        unsafe self.images = try symbol("material_design_images_read")
        unsafe self.picture = try symbol("material_design_image_set")
        unsafe self.drop = try symbol("material_design_destroy")
        unsafe self.create = try symbol("material_program_create")
        unsafe self.bake = try symbol("material_program_bake")
        unsafe self.encode = try symbol("material_program_encode")
        unsafe self.sample = try symbol("material_program_sample")
        unsafe self.discard = try symbol("material_program_destroy")
        unsafe self.furnish = try symbol("material_studio_create")
        unsafe self.clear = try symbol("material_studio_destroy")
        unsafe self.raise = try symbol("material_scene_create")
        unsafe self.light = try symbol("material_scene_light")
        unsafe self.shows = try symbol("material_scene_show_supports")
        unsafe self.show = try symbol("material_scene_show")
        unsafe self.spread = try symbol("material_maps_show")
        unsafe self.lower = try symbol("material_scene_destroy")
        self.aim = try symbol("material_camera_aim")
        unsafe self.preview = try symbol("material_sheet_preview")
    }

    deinit { _ = unsafe dlclose(UnsafeMutableRawPointer(bitPattern: handle)) }

    @unsafe func settled(_ call: (UnsafeMutablePointer<OpaquePointer?>) -> MaterialStatus) throws(RenderingError) {
        var error: OpaquePointer?
        let status = unsafe call(&error)
        defer { unsafe release(error) }
        switch status {
        case .done: ()
        default:
            let (text, spot) = unsafe (String(cString: message(error)), String(cString: place(error)))
            let details = [NSLocalizedDescriptionKey: text].merging(spot.isEmpty ? [:] : [NSLocalizedFailureReasonErrorKey: spot]) { stated, _ in stated }
            throw .renderFailed(NSError(domain: "Materials", code: Int(status.rawValue), userInfo: details))
        }
    }

    @unsafe func made(_ call: (UnsafeMutablePointer<OpaquePointer?>, UnsafeMutablePointer<OpaquePointer?>) -> MaterialStatus) throws(RenderingError) -> UInt {
        var value: OpaquePointer?
        try unsafe settled { error in unsafe call(&value, error) }
        return UInt(bitPattern: value)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@unsafe func opaque(_ resource: any MTLResource) -> UnsafeMutableRawPointer { unsafe Unmanaged.passUnretained(resource as AnyObject).toOpaque() }
