internal import Darwin
public import Foundation
public import MaterialsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import SchedulingLayout
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialPattern: Sendable {
    public var kind: MaterialFieldKind
    public var image: (any MTLTexture)?
    public var property: MaterialProperty
    public var lane: UInt32
    public var radius: Float
    public var scale: Float
    public var offset: SIMD3<Float>
    public var octaves: UInt32
    public var seed: UInt32
    public var range: ClosedRange<Float>

    public init(
        _ kind: MaterialFieldKind, image: (any MTLTexture)? = nil, property: MaterialProperty = .base, lane: UInt32 = 0, radius: Float = 0, scale: Float = 1, offset: SIMD3<Float> = .zero,
        octaves: UInt32 = 1, seed: UInt32 = 0, range: ClosedRange<Float> = 0...1
    ) {
        self.kind = kind
        self.image = image
        self.property = property
        self.lane = lane
        self.radius = radius
        self.scale = scale
        self.offset = offset
        self.octaves = octaves
        self.seed = seed
        self.range = range
    }

    fileprivate var record: MaterialField {
        unsafe MaterialField(
            image: image.map(opaque), kind: kind, property: property, lane: lane, radius: radius, scale: scale, offset: PackedFloat3(x: offset.x, y: offset.y, z: offset.z), octaves: octaves, seed: seed,
            least: range.lowerBound, most: range.upperBound)
    }
}

public struct Material: Sendable {
    public struct Control: Sendable {
        public var parameter: String
        public var least: SIMD4<Float>
        public var most: SIMD4<Float>
        public var pattern: MaterialPattern

        public init(_ parameter: String, from least: SIMD4<Float>, to most: SIMD4<Float>, over pattern: MaterialPattern) {
            self.parameter = parameter
            self.least = least
            self.most = most
            self.pattern = pattern
        }
    }

    public struct Node: Sendable {
        public var stage: String
        public var record: Data
        public var varying: [Control]
        public var before: Int
        public var second: Int

        public init<Record: BitwiseCopyable>(_ stage: String, _ record: Record, varying: [Control] = [], before: Int, second: Int = 0) {
            self.stage = stage
            self.record = withUnsafeBytes(of: record) { bytes in unsafe Data(bytes) }
            self.varying = varying
            self.before = before
            self.second = second
        }
    }

    public var nodes: [Node]
    public var formed: Int

    public init(nodes: [Node] = [], formed: Int = 0) {
        self.nodes = nodes
        self.formed = formed
    }

    public func then<Record: BitwiseCopyable>(_ stage: String, _ record: Record, varying: [Control] = []) -> Self {
        Self(nodes: nodes + [Node(stage, record, varying: varying, before: nodes.count)], formed: formed)
    }

    public func joined<Record: BitwiseCopyable>(with other: Self, by stage: String, _ record: Record, varying: [Control] = []) -> Self {
        let moved = other.nodes.map { node in
            var next = node
            next.before = node.before == 0 ? 0 : node.before + nodes.count
            next.second = node.second == 0 ? 0 : node.second + nodes.count
            return next
        }
        let count = nodes.count + moved.count
        return Self(nodes: nodes + moved + [Node(stage, record, varying: varying, before: nodes.count, second: count)], formed: formed)
    }
}

@safe public final class MaterialLibrary: Sendable {
    public struct Stage: Sendable {
        public let name: String
        public let size: Int
        public let presets: [String: Data]
        fileprivate let controls: [String: (offset: UInt32, lanes: UInt32, scalar: MaterialScalar)]
    }

    private static let names = (binary: "librasm-material-shaders.dylib", shaders: "rasm-material-shaders.metallib", listing: "rasm-material-shaders.json")

    fileprivate let runtime: Runtime
    fileprivate let address: UInt
    public let device: any MTLDevice
    public let stages: [String: Stage]

    public init(folder: URL, device: any MTLDevice, archives: URL? = nil) throws(RenderingError) {
        let runtime = try Runtime(folder.appending(component: Self.names.binary))
        let listing = try RenderingError.bridging(as: { .libraryNotFound(folder, $0) }) { try Data(contentsOf: folder.appending(component: Self.names.listing)) }
        let shaders = folder.appending(component: Self.names.shaders).path(percentEncoded: false)
        let opened = try shaders.withCString { path throws(RenderingError) in
            try unsafe listing.withUnsafeBytes { text throws(RenderingError) in
                let source = unsafe MaterialShaders(path: path, bytes: nil, size: 0, listing: text.baseAddress?.assumingMemoryBound(to: CChar.self), listingSize: text.count)
                let kept = archives?.path(percentEncoded: false)
                return try withUnsafePointer(to: source) { source throws(RenderingError) in
                    try unsafe runtime.made { library, error in
                        unsafe runtime.open(materialsLayoutInterfaceDigest, Unmanaged.passUnretained(device as AnyObject).toOpaque(), source, 1, kept, library, error)
                    }
                }
            }
        }
        self.runtime = runtime
        self.address = opened
        self.device = device
        var listed: UnsafePointer<MaterialStage>?
        let count = unsafe runtime.stages(OpaquePointer(bitPattern: opened), &listed)
        let records = unsafe UnsafeBufferPointer(start: listed, count: count)
        self.stages = unsafe Dictionary(
            uniqueKeysWithValues: records.map { stage in
                let presets = unsafe UnsafeBufferPointer(start: stage.presets, count: stage.presetCount).map { preset in
                    unsafe (String(cString: preset.name), Data(bytes: preset.record, count: stage.size))
                }
                let controls = unsafe UnsafeBufferPointer(start: stage.parameters, count: stage.parameterCount).map { control in
                    unsafe (String(cString: control.path), (offset: control.offset, lanes: control.lanes, scalar: control.scalar))
                }
                let name = unsafe String(cString: stage.name)
                return unsafe (name, Stage(name: name, size: stage.size, presets: Dictionary(uniqueKeysWithValues: presets), controls: Dictionary(uniqueKeysWithValues: controls)))
            })
    }

    deinit { unsafe runtime.close(OpaquePointer(bitPattern: address)) }

    public func program(_ material: Material) throws(RenderingError) -> MaterialProgram { try MaterialProgram(material, in: self) }
}

@safe public final class MaterialProgram: Sendable {
    public struct Domain: Sendable {
        public var placement: MaterialPlacement
        public var width: Int
        public var height: Int
        public var positions: (any MTLTexture)?
        public var charts: (any MTLTexture)?
        public var tiled: Bool
        public var overlap: Float
        public var feather: Float

        public init(
            placement: MaterialPlacement, width: Int, height: Int, positions: (any MTLTexture)? = nil, charts: (any MTLTexture)? = nil, tiled: Bool = false, overlap: Float = 0, feather: Float = 0
        ) {
            self.placement = placement
            self.width = width
            self.height = height
            self.positions = positions
            self.charts = charts
            self.tiled = tiled
            self.overlap = overlap
            self.feather = feather
        }
    }

    public struct Plane: Sendable {
        public var texture: any MTLTexture
        public var property: MaterialProperty
        public var range: ClosedRange<Float>

        public init(_ property: MaterialProperty, into texture: any MTLTexture, range: ClosedRange<Float> = 0...0) {
            self.property = property
            self.texture = texture
            self.range = range
        }
    }

    private let library: MaterialLibrary
    private let address: UInt
    private let images: [any MTLTexture]

    fileprivate init(_ material: Material, in library: MaterialLibrary) throws(RenderingError) {
        let arena = Arena()
        let nodes = try unsafe material.nodes.map { node throws(RenderingError) in
            let varying = try unsafe node.varying.map { control throws(RenderingError) in
                switch library.stages[node.stage]?.controls[control.parameter] {
                case let place?:
                    unsafe MaterialVarying(
                        least: control.least, most: control.most, offset: place.offset, lanes: place.lanes, scalar: place.scalar, reserved: 0, field: control.pattern.record)
                case nil: throw .init(.functionNotFound(["\(node.stage).\(control.parameter)"]))
                }
            }
            return unsafe MaterialNode(
                stage: arena.copy(node.stage.utf8CString), record: UnsafeRawPointer(arena.copy(node.record)), size: node.record.count, varying: arena.copy(varying), varyingCount: varying.count,
                before: UInt32(node.before), second: UInt32(node.second))
        }
        let graph = unsafe MaterialGraph(nodes: arena.copy(nodes), count: nodes.count, formed: material.formed)
        self.library = library
        self.images = material.nodes.flatMap(\.varying).compactMap(\.pattern.image)
        self.address = try withExtendedLifetime(arena) { () throws(RenderingError) in
            try withUnsafePointer(to: graph) { graph throws(RenderingError) in
                try unsafe library.runtime.made { program, error in unsafe library.runtime.create(OpaquePointer(bitPattern: library.address), graph, program, error) }
            }
        }
    }

    deinit { unsafe library.runtime.discard(OpaquePointer(bitPattern: address)) }

    @concurrent public func bake(
        _ planes: [Plane], over domain: Domain, rows: (any MTLTexture)? = nil, environment: MaterialEnvironment = unsafe .init(), pace: scheduling_pace = scheduling_pace_shared
    ) async throws(RenderingError) {
        let arena = Arena()
        let wrap: TextureWrapMode = domain.tiled ? .periodic : .clamp
        let stored = unsafe planes.map { plane in
            unsafe MaterialPlane(texture: opaque(plane.texture), property: plane.property, least: plane.range.lowerBound, most: plane.range.upperBound, reserved: 0)
        }
        let bake = unsafe MaterialBake(
            domain: MaterialDomain(
                placement: domain.placement, positions: domain.positions.map(opaque), charts: domain.charts.map(opaque), width: UInt32(domain.width), height: UInt32(domain.height), across: wrap, down: wrap,
                overlap: domain.overlap, feather: domain.feather),
            environment: environment, planes: arena.copy(stored), planeCount: stored.count, rows: rows.map(opaque), rowMask: rows.map(allRows) ?? 0, pace: pace)
        try withExtendedLifetime((arena, planes, domain, rows)) { () throws(RenderingError) in
            try withUnsafePointer(to: bake) { bake throws(RenderingError) in
                try unsafe library.runtime.settled { error in unsafe library.runtime.bake(OpaquePointer(bitPattern: address), bake, error) }
            }
        }
    }

    @concurrent public func baked(over domain: Domain, environment: MaterialEnvironment = unsafe .init(), pace: scheduling_pace = scheduling_pace_shared) async throws(RenderingError) -> BakedMaterial {
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type2DArray
        descriptor.pixelFormat = .rgba32Float
        (descriptor.width, descriptor.height, descriptor.arrayLength) = (domain.width, domain.height, MemoryLayout<MaterialTexel>.size / MemoryLayout<SIMD4<Float>>.size)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        let rows = try library.device.texture(descriptor)
        try await unsafe bake([], over: domain, rows: rows, environment: environment, pace: pace)
        return BakedMaterial(rows: rows, texel: domain.placement.texel)
    }

    @concurrent public func preview(_ sheet: MaterialSheet = .quick, pixels: Int = 512) async throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba32Float, width: pixels * sheet.views.rawValue.nonzeroBitCount, height: pixels, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        let picture = try library.device.texture(descriptor)
        try withUnsafePointer(to: sheet) { sheet throws(RenderingError) in
            try unsafe library.runtime.settled { error in unsafe library.runtime.preview(OpaquePointer(bitPattern: address), sheet, nil, opaque(picture), error) }
        }
        return picture
    }
}

// --- [LIGHTING]

public struct BakedMaterial: Sendable {
    public let rows: any MTLTexture
    public let texel: Float

    @unsafe fileprivate var record: MaterialMaps {
        let extent = SIMD2(Float(rows.width) * texel, Float(rows.height) * texel)
        return unsafe MaterialMaps(uniformTexel: material_texel_unformed(), rows: opaque(rows), rowMask: allRows(of: rows), extent: extent, program: nil, corner: .init(), texels: 0)
    }
}

@safe public final class Studio: Sendable {
    private let library: MaterialLibrary
    fileprivate let address: UInt

    public init(_ lights: [LightRecord], backdrop: StudioLight = .photographic, panorama: (any MTLTexture)? = nil, size: Float = 1, in library: MaterialLibrary) throws(RenderingError) {
        self.library = library
        self.address = try lights.withUnsafeBufferPointer { lights throws(RenderingError) in
            let lighting = unsafe MaterialLighting(
                lights: lights.baseAddress, pictures: nil, lightCount: lights.count, panorama: panorama.map(opaque), backdrop: backdrop, turn: PackedQuaternion(0, 0, 0, 1),
                gain: PackedFloat3(x: 1, y: 1, z: 1), size: size, side: 512, filteredSide: 128)
            return try withExtendedLifetime(panorama) { () throws(RenderingError) in try withUnsafePointer(to: lighting) { lighting throws(RenderingError) in
                try unsafe library.runtime.made { studio, error in unsafe library.runtime.furnish(OpaquePointer(bitPattern: library.address), lighting, studio, error) }
            } }
        }
    }

    deinit { unsafe library.runtime.clear(OpaquePointer(bitPattern: address)) }
}

@safe public final class MaterialScene: Sendable {
    private let library: MaterialLibrary
    private let address: UInt
    private let turn = Mutex(())

    public init(_ baked: BakedMaterial, as relief: MaterialRelief, positions: (any MTLTexture)? = nil, in library: MaterialLibrary) throws(RenderingError) {
        let body = unsafe MaterialBody(maps: baked.record, relief: relief, positions: positions.map(opaque), strands: nil, strandCount: 0)
        self.library = library
        self.address = try withExtendedLifetime((baked, positions)) { () throws(RenderingError) in try withUnsafePointer(to: body) { body throws(RenderingError) in
            try unsafe library.runtime.made { scene, error in unsafe library.runtime.raise(OpaquePointer(bitPattern: library.address), body, scene, error) }
        } }
    }

    deinit { unsafe library.runtime.lower(OpaquePointer(bitPattern: address)) }

    @concurrent public func light(_ shot: MaterialShot = .quick, by studio: Studio, into radiance: any MTLTexture, pace: scheduling_pace = scheduling_pace_shared) async throws(RenderingError) {
        let picture = unsafe MaterialPicture(radiance: opaque(radiance), normals: nil, diffuse: nil, specular: nil, depths: nil, motions: nil, roughness: nil)
        try withUnsafePointer(to: shot) { shot throws(RenderingError) in
            try withUnsafePointer(to: picture) { picture throws(RenderingError) in
                try unsafe library.runtime.settled { error in unsafe library.runtime.light(OpaquePointer(bitPattern: address), OpaquePointer(bitPattern: studio.address), shot, picture, pace, error) }
            }
        }
    }

    @concurrent public func show(_ shot: MaterialShot = .quick, by studio: Studio, on output: any MTLTexture, scale: Float = 1, pace: scheduling_pace = scheduling_pace_frame) async throws(RenderingError) {
        try turn.withLock { _ throws(RenderingError) in
            try withUnsafePointer(to: shot) { shot throws(RenderingError) in
                try unsafe library.runtime.settled { error in
                    unsafe library.runtime.show(OpaquePointer(bitPattern: address), OpaquePointer(bitPattern: studio.address), shot, opaque(output), scale, pace, error)
                }
            }
        }
    }
}

// --- [NATIVE]

@safe private final class Arena {
    private var held: [UnsafeMutableRawBufferPointer] = []

    @unsafe func copy<Elements: Collection>(_ elements: Elements) -> UnsafePointer<Elements.Element> where Elements.Element: BitwiseCopyable {
        let stored = unsafe UnsafeMutableBufferPointer<Elements.Element>.allocate(capacity: max(elements.count, 1))
        _ = unsafe stored.initialize(fromContentsOf: elements)
        unsafe held.append(UnsafeMutableRawBufferPointer(stored))
        return unsafe UnsafePointer(stored.baseAddress!)
    }

    deinit { unsafe held.forEach { buffer in unsafe buffer.deallocate() } }
}

@safe private final class Runtime: Sendable {
    typealias Handle = UnsafeMutablePointer<OpaquePointer?>

    private let handle: UInt
    private let message: @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>
    private let release: @convention(c) (OpaquePointer?) -> Void
    let open: @convention(c) (UInt64, UnsafeMutableRawPointer, UnsafePointer<MaterialShaders>, Int, UnsafePointer<CChar>?, Handle, Handle?) -> MaterialStatus
    let stages: @convention(c) (OpaquePointer?, UnsafeMutablePointer<UnsafePointer<MaterialStage>?>) -> Int
    let close: @convention(c) (OpaquePointer?) -> Void
    let create: @convention(c) (OpaquePointer?, UnsafePointer<MaterialGraph>, Handle, Handle?) -> MaterialStatus
    let bake: @convention(c) (OpaquePointer?, UnsafePointer<MaterialBake>, Handle?) -> MaterialStatus
    let preview: @convention(c) (OpaquePointer?, UnsafePointer<MaterialSheet>, OpaquePointer?, UnsafeMutableRawPointer, Handle?) -> MaterialStatus
    let discard: @convention(c) (OpaquePointer?) -> Void
    let furnish: @convention(c) (OpaquePointer?, UnsafePointer<MaterialLighting>, Handle, Handle?) -> MaterialStatus
    let clear: @convention(c) (OpaquePointer?) -> Void
    let raise: @convention(c) (OpaquePointer?, UnsafePointer<MaterialBody>, Handle, Handle?) -> MaterialStatus
    let light: @convention(c) (OpaquePointer?, OpaquePointer?, UnsafePointer<MaterialShot>, UnsafePointer<MaterialPicture>, scheduling_pace, Handle?) -> MaterialStatus
    let show: @convention(c) (OpaquePointer?, OpaquePointer?, UnsafePointer<MaterialShot>, UnsafeMutableRawPointer, Float, scheduling_pace, Handle?) -> MaterialStatus
    let lower: @convention(c) (OpaquePointer?) -> Void

    init(_ library: URL) throws(RenderingError) {
        func found(_ address: UnsafeMutableRawPointer?, _ reason: @autoclosure () -> RenderingError.Reason) throws(RenderingError) -> UnsafeMutableRawPointer {
            switch unsafe address {
            case let address?: unsafe address
            case nil: throw .init(reason())
            }
        }
        let opened = try unsafe found(dlopen(library.path(percentEncoded: false), RTLD_NOW | RTLD_LOCAL | RTLD_FIRST), .unavailable(.materials))
        func symbol<Function>(_ name: String) throws(RenderingError) -> Function { try unsafe unsafeBitCast(found(dlsym(opened, name), .functionNotFound([name])), to: Function.self) }
        self.handle = unsafe UInt(bitPattern: opened)
        unsafe self.message = try symbol("material_error_message_read")
        unsafe self.release = try symbol("material_error_destroy")
        unsafe self.open = try symbol("material_library_open")
        unsafe self.stages = try symbol("material_library_stages_read")
        unsafe self.close = try symbol("material_library_destroy")
        unsafe self.create = try symbol("material_program_create")
        unsafe self.bake = try symbol("material_program_bake")
        unsafe self.preview = try symbol("material_program_preview")
        unsafe self.discard = try symbol("material_program_destroy")
        unsafe self.furnish = try symbol("material_studio_create")
        unsafe self.clear = try symbol("material_studio_destroy")
        unsafe self.raise = try symbol("material_scene_create")
        unsafe self.light = try symbol("material_scene_light")
        unsafe self.show = try symbol("material_scene_show")
        unsafe self.lower = try symbol("material_scene_destroy")
    }

    deinit { _ = unsafe dlclose(UnsafeMutableRawPointer(bitPattern: handle)) }

    @unsafe func settled(_ call: (Handle) -> MaterialStatus) throws(RenderingError) {
        var error: OpaquePointer?
        let status = unsafe call(&error)
        defer { unsafe release(error) }
        switch status {
        case .done: ()
        default:
            let text = unsafe String(cString: message(error))
            throw .init(.renderFailed(NSError(domain: "Materials", code: Int(status.rawValue), userInfo: [NSLocalizedDescriptionKey: text])))
        }
    }

    @unsafe func made(_ call: (Handle, Handle) -> MaterialStatus) throws(RenderingError) -> UInt {
        var value: OpaquePointer?
        try unsafe settled { error in unsafe call(&value, error) }
        return unsafe UInt(bitPattern: value)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@unsafe private func opaque(_ texture: any MTLTexture) -> UnsafeMutableRawPointer { unsafe Unmanaged.passUnretained(texture as AnyObject).toOpaque() }

private func allRows(of texture: any MTLTexture) -> UInt32 { (1 << UInt32(texture.arrayLength)) - 1 }
