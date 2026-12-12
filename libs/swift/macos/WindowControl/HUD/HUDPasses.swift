internal import AppKit
internal import Interface
internal import CoreGraphics
internal import Effects
internal import Encoding
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Observation
internal import Rendering
internal import QuartzCore
internal import ShaderLayout
internal import SwiftUI
internal import Desktop

// --- [TYPES] ---------------------------------------------------------------------------

public enum ZoneAppearance: String, CaseIterable, Codable, Sendable {
    case system, glass, custom

    var shaderValue: ShaderZoneAppearance {
        switch self {
        case .system: .system
        case .glass: .glass
        case .custom: .custom
        }
    }
}

enum TilingGuideKind: String, CaseIterable, Codable, Sendable {
    case dropZone, dwindleSplit, snapStrip, resizeSeam, zoneDivider

    var shaderValue: GuideKind {
        switch self {
        case .dropZone: .dropZone
        case .dwindleSplit: .dwindleSplit
        case .snapStrip: .snapStrip
        case .resizeSeam: .resizeSeam
        case .zoneDivider: .zoneDivider
        }
    }
}

public enum FocusBorderStyle: String, CaseIterable, Codable, Sendable {
    case solid, rotatingGradient, aurora, sheen, ring, glow, dashed, breathingGlow, cornerBrackets, neonPulse, liquidShimmer, chromaticRim, magneticSnap

    var shaderValue: ShaderBorderStyle {
        switch self {
        case .solid: .solid
        case .rotatingGradient: .rotatingGradient
        case .aurora: .aurora
        case .sheen: .sheen
        case .ring: .ring
        case .glow: .glow
        case .dashed: .dashed
        case .breathingGlow: .breathingGlow
        case .cornerBrackets: .cornerBrackets
        case .neonPulse: .neonPulse
        case .liquidShimmer: .liquidShimmer
        case .chromaticRim: .chromaticRim
        case .magneticSnap: .magneticSnap
        }
    }
}

public enum FocusBorderAlignment: String, CaseIterable, Codable, Sendable {
    case inside, center, outside

    var shaderValue: ShaderBorderAlignment {
        switch self {
        case .inside: .inside
        case .center: .center
        case .outside: .outside
        }
    }
}

public enum WindowProxyMode: String, CaseIterable, Codable, Sendable {
    case card, genie, dissolve, burn, wipe, pixelate, circle, edgePeek

    var shaderValue: ShaderWindowProxyMode {
        switch self {
        case .card: .card
        case .genie: .genie
        case .dissolve: .dissolve
        case .burn: .burn
        case .wipe: .wipe
        case .pixelate: .pixelate
        case .circle: .circle
        case .edgePeek: .edgePeek
        }
    }
}

enum HUDShaderPass: Hashable, Sendable {
    case radialMenu
    case zoneQuad(appearance: ZoneAppearance?)
    case zoneField(appearance: ZoneAppearance?)
    case tilingGuide(kind: TilingGuideKind?)
    case focusBorder(style: FocusBorderStyle?, glowEnabled: Bool?)
    case windowProxy(mode: WindowProxyMode?)

    var entryPoints: (vertex: String, fragment: String) {
        switch self {
        case .radialMenu: ("radial_menu_vertex", "radial_menu_fragment")
        case .zoneQuad: ("zone_quad_vertex", "zone_overlay_fragment")
        case .zoneField: ("zone_field_vertex", "zone_field_fragment")
        case .tilingGuide: ("tiling_guide_vertex", "tiling_guide_fragment")
        case .focusBorder: ("focus_border_vertex", "focus_border_fragment")
        case .windowProxy: ("window_proxy_vertex", "window_proxy_fragment")
        }
    }

    var functionConstants: FunctionConstants {
        let values: [Int: FunctionConstantValue?] =
            switch self {
            case .radialMenu: [:]
            case .zoneQuad(let appearance), .zoneField(let appearance): [0: appearance.map { value in .uint32(value.shaderValue.rawValue) }]
            case .tilingGuide(let kind): [1: kind.map { value in .uint32(value.shaderValue.rawValue) }]
            case .focusBorder(let style, let glowEnabled): [0: style.map { value in .uint32(value.shaderValue.rawValue) }, 1: glowEnabled.map(FunctionConstantValue.bool)]
            case .windowProxy(let mode): [0: mode.map { value in .uint32(value.shaderValue.rawValue) }]
            }
        return FunctionConstants(values.compactMapValues(\.self))
    }
}

// --- [MODELS] --------------------------------------------------------------------------

struct HUDOverlayViewport {
    let size: CGSize
    let pixelScale: Float

    var abi: OverlayViewport { OverlayViewport(invSize: SIMD2(1 / Float(max(size.width, 1)), 1 / Float(max(size.height, 1))), pixelScale: pixelScale, invPixelScale: 1 / pixelScale) }
}

struct ZoneInstanceInput: Equatable {
    var bounds: CGRect
    var fillColor: SIMD4<Float>
    var accentColor: SIMD4<Float>
    var borderColor: SIMD4<Float>
    var cornerRadii = BezelRadii.uniform(12)
    var borderWidth: Float = 1
    var glowRadius: Float = 8
    var sensitivityHalo: Float = 0
    var haloWidth: Float = 1
    var progress: Float = 1
    var flags = ZoneFlags.continuousCorners
    var shadowOffset: SIMD2<Float> = .zero

    var abi: ZoneInstance {
        ZoneInstance(
            bounds: bounds.overlayBounds, cornerRadii: cornerRadii.overlayRadii, fillColor: fillColor, accentColor: accentColor, borderColor: borderColor, borderWidth: borderWidth,
            glowRadius: glowRadius, sensitivityHalo: sensitivityHalo, haloWidth: haloWidth, progress: progress, stateFlags: flags, shadowOffset: shadowOffset)
    }
}

struct ZonePassInput: Equatable {
    var glowColor: SIMD4<Float>
    var shadowColor: SIMD4<Float>
    var instances: [ZoneInstanceInput]
    var morphK: Float = 24
    var shadowFeather: Float = 10
    var hdrBoost: Float = 0.15
    var glassRimIntensity: Float = 0.25
    var zoneOffset: UInt32 = 0
    var appearance = ZoneAppearance.glass
    var flags = ZoneFlags.continuousCorners

    func abi(in viewport: HUDOverlayViewport) -> ZonePassUniforms {
        let offset = min(zoneOffset, UInt32(instances.count))
        return ZonePassUniforms(
            viewport: viewport.abi, glowColor: glowColor, shadowColor: shadowColor, morphK: morphK, shadowFeather: shadowFeather, hdrBoost: hdrBoost, glassRimIntensity: glassRimIntensity,
            zoneOffset: offset, zoneCount: UInt32(instances.count) - offset, appearance: appearance.shaderValue, flags: flags)
    }
}

struct TilingGuideInstanceInput: Equatable {
    var bounds: CGRect
    var primaryColor: SIMD4<Float>
    var secondaryColor: SIMD4<Float>
    var pointer: SIMD2<Float>
    var kind: TilingGuideKind
    var lineWidth: Float = 1.5
    var centerRatio: Float = 0.28
    var cornerRadius: Float = 12
    var progress: Float = 1
    var activeSector: UInt32 = 0

    var abi: TilingGuideInstance {
        TilingGuideInstance(
            bounds: bounds.overlayBounds, primaryColor: primaryColor, secondaryColor: secondaryColor, pointer: pointer, lineWidth: lineWidth, centerRatio: centerRatio, cornerRadius: cornerRadius,
            progress: progress, kind: kind.shaderValue, activeSector: activeSector)
    }
}

struct FocusBorderPassInput {
    var instances: [FocusBorderInstance]
    var time: Float = 0
    var hdrBoost: Float = 0.15
    var railWidth: Float = 3
    var sheenWidth: Float = 0.2
    var style = FocusBorderStyle.solid
    var flags: BorderFlags = []

    func abi(in viewport: HUDOverlayViewport) -> FocusBorderUniforms {
        FocusBorderUniforms(viewport: viewport.abi, time: time, hdrBoost: hdrBoost, railWidth: railWidth, sheenWidth: sheenWidth, style: style.shaderValue, flags: flags)
    }
}

struct WindowProxyInstanceInput: Equatable {
    var bounds: CGRect
    var targetBounds: CGRect
    var progress: Float
    var uvBounds = CGRect(x: 0, y: 0, width: 1, height: 1)
    var cornerRadii = BezelRadii.uniform(12)
    var opacity: Float = 1
    var pixelBlockSize: Float = 6
    var edgePeekExtent: Float = 12
    var feather: Float = 0.18
    var shadowPad: Float = 12
    var edge = EdgeDirection.bottom
    var flags = WindowProxyFlags.continuousCorners

    var abi: WindowProxyInstance {
        WindowProxyInstance(
            bounds: bounds.overlayBounds, targetBounds: targetBounds.overlayBounds, uvBounds: uvBounds.overlayBounds, cornerRadii: cornerRadii.overlayRadii, progress: progress, opacity: opacity,
            pixelBlockSize: pixelBlockSize, edgePeekExtent: edgePeekExtent, feather: feather, shadowPad: shadowPad, edge: edge, flags: flags)
    }
}

struct WindowProxyPassInput: Equatable {
    var rimColor = SIMD4<Float>(1, 1, 1, 0.35)
    var shadowColor = SIMD4<Float>(0, 0, 0, 0.28)
    var burnColor = SIMD4<Float>(1, 0.48, 0.14, 0.92)
    var mode = WindowProxyMode.card
    var instances: [WindowProxyInstanceInput] = []
    var shadowFeather: Float = 8
    var rimWidth: Float = 1.5
    var hdrBoost: Float = 0.15
    var burnEmberWidth: Float = 1.5
    var shadowOffset = SIMD2<Float>(0, 2)
    var flags = WindowProxyFlags.continuousCorners

    func abi(in viewport: HUDOverlayViewport) -> WindowProxyUniforms {
        WindowProxyUniforms(
            viewport: viewport.abi, rimColor: rimColor, shadowColor: shadowColor, burnColor: burnColor, shadowFeather: shadowFeather, rimWidth: rimWidth, hdrBoost: hdrBoost,
            burnEmberWidth: burnEmberWidth, shadowOffset: shadowOffset, mode: mode.shaderValue, flags: flags)
    }
}

enum HUDPass {
    case radialMenu(RadialMenuUniforms)
    case zoneQuads(ZonePassInput)
    case zoneField(ZonePassInput)
    case tilingGuides([TilingGuideInstanceInput])
    case focusBorders(FocusBorderPassInput)
    case windowProxies(WindowProxyPassInput, texture: (any MTLTexture)? = nil)

    fileprivate func encoding(
        in viewport: HUDOverlayViewport, device: any MTLDevice, scratch: inout ScratchArena
    ) throws(DomainError<MetalPipelineReason>) -> (shader: HUDShaderPass, buffers: [BufferBinding], texture: (any MTLTexture)?, vertices: Int, instances: Int)? {
        switch self {
        case .radialMenu(let uniforms): (.radialMenu, try scratch.bind(uniforms, [] as [UInt32]), nil, (Int(max(uniforms.segmentCount, 3)) + 1) * 2, 1)
        case .zoneQuads(let input): (.zoneQuad(appearance: input.appearance), try scratch.bind(input.abi(in: viewport), input.instances.map(\.abi)), nil, 4, input.instances.count)
        case .zoneField(let input): (.zoneField(appearance: input.appearance), try scratch.bind(input.abi(in: viewport), input.instances.map(\.abi)), nil, 4, min(input.instances.count, 1))
        case .tilingGuides(let guides):
            (
                .tilingGuide(kind: guides.uniformValue(of: \.kind)), try scratch.bind(ZonePassInput(glowColor: .zero, shadowColor: .zero, instances: []).abi(in: viewport), guides.map(\.abi)), nil, 4,
                guides.count
            )
        case .focusBorders(let input):
            (
                .focusBorder(style: input.style, glowEnabled: input.instances.uniformValue { instance in instance.glowRadius > 0 }), try scratch.bind(input.abi(in: viewport), input.instances), nil,
                10, input.instances.count
            )
        case .windowProxies(let input, nil) where input.mode == .edgePeek:
            (.windowProxy(mode: .edgePeek), try scratch.bind(input.abi(in: viewport), input.instances.map(\.abi)), nil, 4, input.instances.count)
        case .windowProxies(let input, let texture?)
        where texture.device === device && texture.textureType == .type2D && !texture.isFramebufferOnly && (texture.usage.isEmpty || texture.usage.contains(.shaderRead)):
            (.windowProxy(mode: input.mode == .edgePeek ? nil : input.mode), try scratch.bind(input.abi(in: viewport), input.instances.map(\.abi)), texture, 4, input.instances.count)
        case .windowProxies(_, nil): nil
        case .windowProxies(_, .some): throw .init(subject: "WindowHUD", reason: .invalidPassUsage("A proxy requires a sampleable 2D texture from the render device"))
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable final class HUDPipelineRegistry {
    private enum Entry {
        case compiling(Task<Result<any MTLRenderPipelineState, DomainError<MetalPipelineReason>>, Never>)
        case ready(any MTLRenderPipelineState)
        case rejected(DomainError<MetalPipelineReason>)
        case coolingDown(DomainError<MetalPipelineReason>, attempts: Int, until: ContinuousClock.Instant)
    }

    private struct Key: Hashable {
        let device: ObjectIdentifier
        let shader: HUDShaderPass
        let pixelFormat: MTLPixelFormat
        let reflection: UInt
    }

    static let shared = HUDPipelineRegistry()

    @ObservationIgnored private var libraries: [ObjectIdentifier: PipelineLibrary] = [:]
    @ObservationIgnored private var entries: [Key: Entry] = [:]
    private(set) var revision = 0

    func pipeline(for shader: HUDShaderPass, pixelFormat: MTLPixelFormat, device: any MTLDevice) throws(DomainError<MetalPipelineReason>) -> (any MTLRenderPipelineState)? {
        let key = Key(device: ObjectIdentifier(device), shader: shader, pixelFormat: pixelFormat, reflection: 0)
        return switch entry(for: key, device: device) {
        case .compiling, .coolingDown: nil
        case .ready(let pipeline): pipeline
        case .rejected(let error): throw error
        }
    }

    @discardableResult func prewarm(
        _ shader: HUDShaderPass, pixelFormat: MTLPixelFormat, device: any MTLDevice, reflection: MTL4ShaderReflection = []
    ) async -> Result<any MTLRenderPipelineState, DomainError<MetalPipelineReason>> {
        let key = Key(device: ObjectIdentifier(device), shader: shader, pixelFormat: pixelFormat, reflection: reflection.rawValue)
        return switch entry(for: key, device: device) {
        case .compiling(let task): await task.value
        case .ready(let pipeline): .success(pipeline)
        case .rejected(let error), .coolingDown(let error, _, _): .failure(error)
        }
    }

    private func entry(for key: Key, device: any MTLDevice) -> Entry {
        switch entries[key] {
        case .coolingDown(_, let failures, let deadline) where ContinuousClock.now >= deadline: compile(key, device: device, failedAttempts: failures)
        case let entry?: entry
        case nil: compile(key, device: device, failedAttempts: 0)
        }
    }

    private func compile(_ key: Key, device: any MTLDevice, failedAttempts: Int) -> Entry {
        let entry = Entry.compiling(
            Task {
                let result = await Result { () async throws(DomainError<MetalPipelineReason>) -> any MTLRenderPipelineState in
                    let library =
                        switch libraries[key.device] {
                        case let cached?: cached
                        case nil: try PipelineLibrary(device: device)
                        }
                    libraries[key.device] = library
                    return try await library.renderPipeline(
                        vertexFunction: key.shader.entryPoints.vertex, fragmentFunction: key.shader.entryPoints.fragment, colorPixelFormats: [key.pixelFormat], blendModes: [.premultipliedAlpha],
                        functionConstants: key.shader.functionConstants, reflection: MTL4ShaderReflection(rawValue: key.reflection))
                }
                switch result {
                case .success(let pipeline): entries[key] = .ready(pipeline)
                case .failure(let error) where error.reason.isRetryableHUDCompilationFailure:
                    let failures = min(failedAttempts + 1, 6)
                    let deadline = ContinuousClock.now.advanced(by: .milliseconds(125 << failures))
                    entries[key] = .coolingDown(error, attempts: failures, until: deadline)
                    retainRetry(at: deadline)
                case .failure(let error): entries[key] = .rejected(error)
                }
                revision &+= 1
                return result
            })
        entries[key] = entry
        return entry
    }

    private func retainRetry(at deadline: ContinuousClock.Instant) {
        Task { [weak self] in
            switch await Result(catching: { try await ContinuousClock().sleep(until: deadline) }) {
            case .success: self?.revision &+= 1
            case .failure: break
            }
        }
    }
}

private extension MetalPipelineReason {
    var isRetryableHUDCompilationFailure: Bool {
        switch self {
        case .resourceCreationFailed, .libraryNotFound, .cancelled: true
        case .pipelineCompilationFailed(_, let error):
            switch (error as? MTLLibraryError)?.code {
            case .unsupported, .compileFailure, .compileWarning, .functionNotFound: false
            default: true
            }
        default: false
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PassGraph {
    @MainActor mutating func hudPass(
        _ passes: [HUDPass], viewport: HUDOverlayViewport, target: any MTLTexture, loadAction: MTLLoadAction = .clear, onEncoded: () -> Void = {}
    ) throws(DomainError<MetalPipelineReason>) {
        let encodings = try passes.map { pass throws(DomainError<MetalPipelineReason>) in try pass.encoding(in: viewport, device: target.device, scratch: &scratch) }.compactMap(\.self).filter {
            encoding in encoding.instances > 0
        }
        let draws = try encodings.map { encoding throws(DomainError<MetalPipelineReason>) in
            try HUDPipelineRegistry.shared.pipeline(for: encoding.shader, pixelFormat: target.pixelFormat, device: target.device).map { pipeline throws(DomainError<MetalPipelineReason>) in
                (pipeline: pipeline, table: try argumentTable(buffers: encoding.buffers, textures: [encoding.texture]), encoding: encoding)
            }
        }.compactMap(\.self)
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.colorAttachments[0].texture = target
        descriptor.colorAttachments[0].loadAction = loadAction
        descriptor.colorAttachments[0].clearColor = MTLClearColor()
        descriptor.colorAttachments[0].storeAction = .store
        let usages =
            [PassResourceUsage(resource: target, access: loadAction == .load ? .readWrite(stages: .fragment) : .write(stages: .fragment))]
            + draws.compactMap(\.encoding.texture).map { texture in PassResourceUsage(resource: texture, access: .read(stages: .fragment)) }
        try renderPass(descriptor: descriptor, label: "WindowHUD", usages: usages) { scope in
            scope.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(target.width), height: Double(target.height), znear: 0, zfar: 1))
            scope.setScissorRect(MTLScissorRect(x: 0, y: 0, width: target.width, height: target.height))
            draws.forEach { draw in
                scope.setRenderPipelineState(draw.pipeline)
                scope.setArgumentTable(draw.table, atStages: [.vertex, .fragment])
                scope.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: draw.encoding.vertices, instanceCount: draw.encoding.instances)
            }
        }
        switch draws.count {
        case encodings.count where !draws.isEmpty: onEncoded()
        default: break
        }
    }
}

extension PanelProfile {
    static func hudOverlay(level: NSWindow.Level = .floating, glassStyle: NSGlassEffectView.Style? = nil, cornerPolicy: SurfaceCornerPolicy? = nil, interactive: Bool = false) -> Self {
        var profile = Self.hud
        profile.level = level
        profile.constrainToVisibleFrame = false
        profile.ignoresMouseEvents = !interactive
        profile.prefersMouseMovedEvents = interactive
        profile.usesFirstMouse = interactive
        profile.chrome.glassStyle = glassStyle
        profile.chrome.hasShadow = false
        profile.chrome.cornerPolicy = cornerPolicy ?? profile.chrome.cornerPolicy
        return profile
    }
}

private extension ScratchArena {
    mutating func bind<Uniforms: BitwiseCopyable, Instance: BitwiseCopyable>(_ uniforms: Uniforms, _ instances: [Instance]) throws(DomainError<MetalPipelineReason>) -> [BufferBinding] {
        let header = try allocate(uniforms)
        let payload = try allocate(instances.span)
        return [.buffer(header.buffer, offset: header.offset), payload.byteCount == 0 ? .address(0) : .buffer(payload.buffer, offset: payload.offset)]
    }
}

private extension Collection {
    func uniformValue<Value: Equatable>(of value: (Element) -> Value) -> Value? { first.map(value).flatMap { shared in allSatisfy { element in value(element) == shared } ? shared : nil } }
}

extension CGRect { var overlayBounds: SIMD4<Float> { SIMD4(Float(minX), Float(minY), Float(width), Float(height)) } }

extension BezelRadii { var overlayRadii: SIMD4<Float> { SIMD4(Float(topLeading), Float(topTrailing), Float(bottomLeading), Float(bottomTrailing)) } }

// --- [COMPOSITION] ---------------------------------------------------------------------

struct HUDMetalCanvas: View {
    static let defaultConfiguration = MetalSurfaceConfiguration(
        preferredMinimumFrameRate: 80, preferredMaximumFrameRate: 120, preferredFrameRate: 120, frameBudgetSeconds: 0.008, drawableAccess: .renderAttachment)

    var configuration = Self.defaultConfiguration
    var renderActivity = RenderActivity.active
    var accent: AdaptiveColor?
    var onPresentation: (@MainActor @Sendable () -> Void)?
    let passes: @MainActor @Sendable (HUDOverlayViewport, EffectContext, EffectBudget) -> [HUDPass]

    var body: some View {
        _ = HUDPipelineRegistry.shared.revision
        return MetalSurface(configuration: configuration) { graph, drawable, drawableSize, _, context, budget throws(DomainError<MetalPipelineReason>) in
            let viewport = HUDOverlayViewport(size: drawableSize.applying(CGAffineTransform(scaleX: context.pixelLength, y: context.pixelLength)), pixelScale: Float(1 / context.pixelLength))
            try graph.hudPass(passes(viewport, context, budget), viewport: viewport, target: drawable.texture) {
                _ = onPresentation.map { notify in
                    drawable.addPresentedHandler { presented in
                        switch presented.presentedTime {
                        case let time where time.isFinite && time > 0: Task { @MainActor in notify() }
                        default: break
                        }
                    }
                }
            }
        }.environment(\.themeAccent, accent ?? inheritedAccent).renderActivity(renderActivity)
    }

    @Environment(\.themeAccent) private var inheritedAccent
}
