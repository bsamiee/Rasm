internal import Interface
public import CoreGraphics
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct SurfaceRegion: Equatable, Sendable {
    public let frame: CGRect
    public let radii: RectangleCornerRadii

    public init(_ frame: CGRect, radii: RectangleCornerRadii = .init()) {
        self.frame = frame.standardized
        self.radii = radii
    }

    public init(_ frame: CGRect, radius: CGFloat) { self.init(frame, radii: .init(topLeading: radius, bottomLeading: radius, bottomTrailing: radius, topTrailing: radius)) }

    fileprivate var rectangle: SIMD4<Float> { SIMD4(Float(frame.minX), Float(frame.minY), Float(frame.width), Float(frame.height)) }

    fileprivate func corners(isRTL: Bool) -> SIMD4<Float> {
        let normal = SIMD4(Float(radii.topLeading), Float(radii.topTrailing), Float(radii.bottomLeading), Float(radii.bottomTrailing))
        return isRTL ? SIMD4(normal.y, normal.x, normal.w, normal.z) : normal
    }

    fileprivate func fields(isRTL: Bool) -> [Float] {
        let rect = rectangle
        let corners = corners(isRTL: isRTL)
        return [rect.x, rect.y, rect.z, rect.w, corners.x, corners.y, corners.z, corners.w]
    }

    fileprivate var isDrawable: Bool { !frame.isEmpty && !frame.isInfinite && frame.minX.isFinite && frame.minY.isFinite && frame.width.isFinite && frame.height.isFinite }

    fileprivate func fillRadius(from press: CGPoint, progress: CGFloat, isRTL: Bool) -> CGFloat {
        let point = CGPoint(x: min(max(press.x, frame.minX), frame.maxX) - frame.minX, y: min(max(press.y, frame.minY), frame.maxY) - frame.minY)
        let far = hypot(max(point.x, frame.width - point.x), max(point.y, frame.height - point.y))
        let width = frame.width
        let height = frame.height
        let radii = corners(isRTL: isRTL)
        let count = 64
        let rows = (0..<count).map { row in
            let y = (CGFloat(row) + 0.5) * height / CGFloat(count)
            let top = y < height / 2
            let left = CGFloat(top ? radii.x : radii.z)
            let right = CGFloat(top ? radii.y : radii.w)
            let distance = top ? y : height - y
            let inset = { (radius: CGFloat) -> CGFloat in
                let r = min(max(radius * 1.52866495, 0), min(width, height) / 2)
                let offset = r > 0 ? max(0, 1 - distance / r) : 0
                return r * (1 - pow(1 - pow(offset, 3.2588473), 1 / 3.2588473))
            }
            return (y: y - point.y, left: inset(left) - point.x, right: width - inset(right) - point.x)
        }
        let target = rows.reduce(0) { area, row in area + row.right - row.left } * progress
        let interval = (0..<16).reduce((lower: CGFloat.zero, upper: far)) { range, _ in
            let radius = (range.lower + range.upper) / 2
            let area = rows.reduce(CGFloat.zero) { area, row in
                let half = sqrt(max(0, (radius - abs(row.y)) * (radius + abs(row.y))))
                return area + max(0, min(row.right, half) - max(row.left, -half))
            }
            return area < target ? (radius, range.upper) : (range.lower, radius)
        }
        return (interval.lower + interval.upper) / 2
    }
}

public struct SelectionAnts: Equatable, Sendable {
    public enum Distance: Equatable, Sendable {
        case signed
        case normalized(range: CGFloat)
    }

    public let first: Color
    public let second: Color
    public let dash: CGFloat
    public let width: CGFloat
    public let speed: CGFloat

    public init(first: Color = .white, second: Color = .black, dash: CGFloat = 5, width: CGFloat = 1, speed: CGFloat = 18) {
        self.first = first
        self.second = second
        self.dash = dash
        self.width = width
        self.speed = speed
    }

    fileprivate func uniforms(phase: CGFloat, pixel: CGFloat, distance: Distance, context: EffectContext) -> InterfaceEffectUniforms {
        let span: CGFloat =
            switch distance {
            case .signed: 0
            case .normalized(let range): max(pixel, range)
            }
        return InterfaceEffectUniforms(
            parameters: SIMD4(Float((phase + context.time * speed).truncatingRemainder(dividingBy: 2 * max(pixel, dash))), Float(max(pixel, dash)), Float(max(0, width)), Float(pixel)),
            timing: SIMD4(Float(span), 0, 0, 0), primary: context.resolveRGBA(first), secondary: context.resolveRGBA(second))
    }

    public func encode(
        distance: any MTLTexture, into output: any MTLTexture, graph: inout PassGraph, encoding: Distance = .signed, over source: (any MTLTexture)? = nil, phase: CGFloat = 0,
        context: EffectContext = .idle
    ) throws(RenderingError) {
        try dispatchEffectKernel(
            "interface_selection_ants_kernel", uniforms: uniforms(phase: phase, pixel: 1, distance: encoding, context: context), output: output, reads: [distance, source], graph: &graph)
    }
}

public struct VoiceOrbActivity: Equatable, Sendable {
    public enum State: Equatable, Sendable { case listening, thinking, speaking }

    public let phase: Double
    public let level: Double
    public let bands: SIMD3<Double>
    public let mix: SIMD3<Double>

    public init(state: State = .listening, phase: Double = 0, level: Double = 0, bands: SIMD3<Double> = .zero) { self.init(phase: phase, level: level, bands: bands, mix: state.mix) }

    private init(phase: Double, level: Double, bands: SIMD3<Double>, mix: SIMD3<Double>) {
        self.phase = phase
        self.level = level
        self.bands = bands
        self.mix = mix
    }

    public func advancing(by elapsed: Double, toward state: State, level target: Double, bands targetBands: SIMD3<Double>, response: Double = 0.12) -> Self {
        let elapsed = max(0, elapsed)
        let blend = 1 - exp(-elapsed / max(0.001, response))
        let level = level + (min(max(0, target), 1) - level) * blend
        let bands = bands + (targetBands - bands) * blend
        let mix = mix + (state.mix - mix) * blend
        let phase = phase + elapsed * (0.24 + 0.95 * (self.level + level) / 2 + 0.50 * mix.z)
        return Self(phase: phase, level: level, bands: bands, mix: mix)
    }
}

extension VoiceOrbActivity.State {
    fileprivate var mix: SIMD3<Double> {
        switch self {
        case .listening: SIMD3(1, 0, 0)
        case .thinking: SIMD3(0, 1, 0)
        case .speaking: SIMD3(0, 0, 1)
        }
    }
}

public enum InterfaceEffect: InlineSurfaceEffect {
    public struct MergeRegion: Equatable, Sendable {
        public let shape: SurfaceRegion
        public let fill: Color?
        public init(_ shape: SurfaceRegion, fill: Color? = nil) {
            self.shape = shape
            self.fill = fill
        }
    }

    public struct Pointer: Equatable, Sendable {
        public let position: CGPoint
        public let presence: CGFloat
        public init(at position: CGPoint, presence: CGFloat = 1) {
            self.position = position
            self.presence = min(max(presence, 0), 1)
        }

        public func advancing(toward position: CGPoint?, by elapsed: Double, duration: Double = 0.15) -> Self {
            let target: CGFloat = position == nil ? 0 : 1
            let amount = CGFloat(min(1, max(0, elapsed) / max(0.001, duration)))
            let next = target > presence ? min(target, presence + amount) : max(target, presence - amount)
            return Self(at: position ?? self.position, presence: next)
        }
    }

    public enum SpotlightSource: Equatable, Sendable {
        case color
        case layer
    }

    case controlMerge([MergeRegion], radius: CGFloat = 10, fill: Color = .clear, rim: Color = .clear, rimWidth: CGFloat = 0)
    case mergedContent([SurfaceRegion], radius: CGFloat = 10, rim: Color = .clear, rimWidth: CGFloat = 0)
    case pointerLight(Pointer, radius: CGFloat = 120, color: Color = .white, borderWidth: CGFloat = 1, cornerRadius: CGFloat = 12, fillIntensity: CGFloat = 0.12)
    case contrastVeil(text: Color, ratio: CGFloat = 4.5, limit: CGFloat = 1, softness: CGFloat = 0.02, blurRadius: CGFloat = 4, luminance: Image? = nil, historyWeight: CGFloat = 0)
    case spotlight([SurfaceRegion], dim: Color = .black.opacity(0.6), feather: CGFloat = 14, rim: Color = .clear, rimWidth: CGFloat = 0, desaturation: CGFloat = 0, source: SpotlightSource = .color)
    case selectionAnts(distance: Image, range: CGFloat, style: SelectionAnts = SelectionAnts(), phase: CGFloat = 0)
    case voiceOrb(VoiceOrbActivity, listening: Color = .cyan, thinking: Color = .indigo, speaking: Color = .mint, rim: CGFloat = 8)
    case pixelLoupe(center: CGPoint, zoom: CGFloat, region: SurfaceRegion? = nil, marked: SIMD2<Int32> = .zero, grid: Color = .black.opacity(0.5), mark: Color = .white)
    case liquidLevel(
        value: CGFloat, tilt: CGFloat = 0, amplitude: CGFloat = 4, phase: Double? = nil, top: Color = .cyan, bottom: Color = .blue, rim: Color = .white.opacity(0.55), region: SurfaceRegion? = nil,
        meniscus: CGFloat = 2)
    case holdFill(progress: CGFloat, press: CGPoint, region: SurfaceRegion? = nil, fill: Color = .accentColor, rim: Color = .white, edgeWidth: CGFloat = 1.5)
    case scanReveal(progress: CGFloat, angle: Angle = .zero, bandWidth: CGFloat = 18, analysis: Image, color: Color = .cyan, gridSpacing: CGFloat = 16, decay: CGFloat = 80)

    public var drivers: EffectDriver {
        switch self {
        case .selectionAnts(_, _, let style, _) where style.speed != 0: .clock
        case .liquidLevel(let value, _, let amplitude, nil, _, _, _, _, _) where value > 0 && value < 1 && amplitude != 0: .clock
        default: []
        }
    }

    public func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let pixel = context.pixelLength
        let frame = CGRect(origin: .zero, size: size)
        let fallback = SurfaceRegion(frame, radius: CGFloat(context.theme.cornerRadius))
        let rgba: (Color) -> SIMD4<Float> = context.resolveRGBA
        let make: (String, InterfaceEffectUniforms, [Shader.Argument]) -> Shader = { name, uniforms, arguments in
            let data = withUnsafeBytes(of: uniforms) { bytes in unsafe Data(bytes) }
            return Shader(
                function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: name),
                arguments: [.boundingRect, .data(data), .workingColors(uniforms.primary, uniforms.secondary, uniforms.tertiary)] + arguments)
        }
        return switch self {
        case .controlMerge(let regions, let radius, let fill, let rim, let width):
            {
                let regions = Array(regions.filter(\.shape.isDrawable).prefix(16))
                let fields = regions.flatMap { region in region.shape.fields(isRTL: context.isRTL) }
                let colors = regions.map { region in region.fill ?? fill }
                let uniforms = InterfaceEffectUniforms(parameters: SIMD4(Float(max(0, radius)), Float(max(0, width)), 0, Float(pixel)), secondary: rgba(rim))
                return .color(make("interface_control_merge", uniforms, [.floatArray(fields), .colorArray(colors)]))
            }()
        case .mergedContent(let regions, let radius, let rim, let width):
            {
                let regions = regions.filter(\.isDrawable).prefix(16)
                let fields = regions.flatMap { region in region.fields(isRTL: context.isRTL) }
                let radius = max(0, radius)
                let reach = radius * (log(Double(max(1, regions.count))) + log(4_000)) + max(width, pixel) + pixel
                let uniforms = InterfaceEffectUniforms(parameters: SIMD4(Float(radius), Float(max(0, width)), Float(reach), Float(pixel)), secondary: rgba(rim))
                return .layer(make("interface_control_merge_layer", uniforms, [.floatArray(fields)]), maxSampleOffset: CGSize(width: reach, height: reach))
            }()
        case .pointerLight(let light, let radius, let color, let borderWidth, let cornerRadius, let intensity):
            {
                let uniforms = InterfaceEffectUniforms(
                    parameters: SIMD4(Float(max(pixel, radius)), Float(light.presence), Float(max(0, borderWidth)), Float(pixel)),
                    timing: SIMD4(Float(light.position.x), Float(light.position.y), Float(min(max(0, intensity), 1)), 0), radii: SIMD4(repeating: Float(max(0, cornerRadius))), primary: rgba(color))
                return .color(make("interface_pointer_light", uniforms, []))
            }()
        case .contrastVeil(let text, let ratio, let limit, let softness, let blur, let luminance, let history):
            {
                let reach = luminance == nil ? max(pixel, blur * budget.sampleScale) : 0
                let uniforms = InterfaceEffectUniforms(
                    parameters: SIMD4(Float(max(1, ratio)), Float(min(max(0, limit), 1)), Float(max(0, softness)), Float(reach)), timing: SIMD4(Float(min(max(0, history), 1)), 0, 0, 0),
                    primary: rgba(text))
                let shader = luminance.map { make("interface_contrast_veil_map", uniforms, [.image($0)]) } ?? make("interface_contrast_veil_layer", uniforms, [])
                return .layer(shader, maxSampleOffset: CGSize(width: reach, height: reach))
            }()
        case .spotlight(let regions, let dim, let feather, let rim, let width, let desaturation, let source):
            {
                let fields = regions.filter(\.isDrawable).flatMap { region in region.fields(isRTL: context.isRTL) }
                let uniforms = InterfaceEffectUniforms(
                    parameters: SIMD4(Float(max(0, feather)), Float(max(0, width)), Float(min(max(0, desaturation), 1)), Float(pixel)), primary: rgba(dim), secondary: rgba(rim))
                return source == .layer
                    ? .layer(make("interface_spotlight_dim_layer", uniforms, [.floatArray(fields)]), maxSampleOffset: .zero) : .color(make("interface_spotlight_dim", uniforms, [.floatArray(fields)]))
            }()
        case .selectionAnts(let distance, let range, let style, let phase):
            { .color(make("interface_selection_ants", style.uniforms(phase: phase, pixel: pixel, distance: .normalized(range: range), context: context), [.image(distance)])) }()
        case .voiceOrb(let state, let listening, let thinking, let speaking, let rim):
            {
                let uniforms = InterfaceEffectUniforms(
                    parameters: SIMD4(Float(state.phase), Float(state.level), Float(max(0, rim)), Float(pixel)), timing: SIMD4(SIMD3<Float>(state.mix), 0), region: SIMD4(SIMD3<Float>(state.bands), 0),
                    primary: rgba(listening), secondary: rgba(thinking), tertiary: rgba(speaking))
                return .color(make("interface_voice_orb", uniforms, []))
            }()
        case .pixelLoupe(let center, let magnification, let region, let marked, let grid, let mark):
            {
                let region = region ?? fallback
                let zoom = max(1, magnification)
                let anchor = CGPoint(x: region.frame.midX, y: region.frame.midY)
                let width = abs(center.x - anchor.x) + region.frame.width / 2 * (1 - 1 / zoom) + pixel
                let height = abs(center.y - anchor.y) + region.frame.height / 2 * (1 - 1 / zoom) + pixel
                let uniforms = InterfaceEffectUniforms(
                    parameters: SIMD4(Float(zoom), Float(marked.x), Float(marked.y), Float(pixel)), timing: SIMD4(Float(center.x), Float(center.y), Float(anchor.x), Float(anchor.y)),
                    region: region.rectangle, radii: region.corners(isRTL: context.isRTL), primary: rgba(grid), secondary: rgba(mark))
                return .layer(make("interface_pixel_loupe", uniforms, []), maxSampleOffset: CGSize(width: width, height: height))
            }()
        case .liquidLevel(let value, let tilt, let amplitude, let phase, let top, let bottom, let rim, let region, let meniscus):
            {
                let region = region ?? fallback
                let uniforms = InterfaceEffectUniforms(
                    parameters: SIMD4(Float(min(max(0, value), 1)), Float(tilt), Float(max(0, amplitude)), Float(pixel)),
                    timing: SIMD4(Float(phase ?? context.time), Float(max(0, meniscus)), Float(pixel), 0), region: region.rectangle, radii: region.corners(isRTL: context.isRTL), primary: rgba(top),
                    secondary: rgba(bottom), tertiary: rgba(rim))
                return .color(make("interface_liquid_level", uniforms, []))
            }()
        case .holdFill(let progress, let press, let region, let fill, let rim, let edgeWidth):
            {
                let region = region ?? fallback
                let p = min(max(progress, 0), 1)
                let point = CGPoint(x: min(max(press.x, region.frame.minX), region.frame.maxX), y: min(max(press.y, region.frame.minY), region.frame.maxY))
                let radius = p > 0 && p < 1 && region.isDrawable ? region.fillRadius(from: point, progress: p, isRTL: context.isRTL) : 0
                let uniforms = InterfaceEffectUniforms(
                    parameters: SIMD4(Float(p), Float(radius), Float(max(0, edgeWidth)), Float(pixel)), timing: SIMD4(Float(point.x), Float(point.y), 0, 0), region: region.rectangle,
                    radii: region.corners(isRTL: context.isRTL), primary: rgba(fill), secondary: rgba(rim))
                return .color(make("interface_hold_fill", uniforms, []))
            }()
        case .scanReveal(let progress, let angle, let width, let analysis, let color, let grid, let decay):
            {
                let uniforms = InterfaceEffectUniforms(
                    parameters: SIMD4(Float(min(max(0, progress), 1)), Float(angle.radians), Float(max(pixel, width)), Float(pixel)),
                    timing: SIMD4(Float(max(pixel, grid)), Float(max(pixel, decay)), 0, 0), primary: rgba(color))
                return .layer(make("interface_scan_reveal", uniforms, [.image(analysis)]), maxSampleOffset: .zero)
            }()
        }
    }
}

extension InterfaceEffectUniforms {
    fileprivate init(
        parameters: SIMD4<Float> = .zero, timing: SIMD4<Float> = .zero, region: SIMD4<Float> = .zero, radii: SIMD4<Float> = .zero, primary: SIMD4<Float> = .zero, secondary: SIMD4<Float> = .zero,
        tertiary: SIMD4<Float> = .zero
    ) {
        self.init()
        self.parameters = parameters
        self.timing = timing
        self.region = region
        self.radii = radii
        self.primary = primary
        self.secondary = secondary
        self.tertiary = tertiary
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VisualEffect {
    public func pointerLight(
        at pointer: InterfaceEffect.Pointer, in space: NamedCoordinateSpace, proxy: GeometryProxy, radius: CGFloat = 120, color: Color = .white, borderWidth: CGFloat = 1, cornerRadius: CGFloat = 12,
        fillIntensity: CGFloat = 0.12, context: EffectContext = .idle
    ) -> some VisualEffect {
        let origin = proxy.frame(in: space).origin
        let local = InterfaceEffect.Pointer(at: CGPoint(x: pointer.position.x - origin.x, y: pointer.position.y - origin.y), presence: pointer.presence)
        return surfaceEffect(
            InterfaceEffect.pointerLight(local, radius: radius, color: color, borderWidth: borderWidth, cornerRadius: cornerRadius, fillIntensity: fillIntensity), in: proxy, context: context)
    }
}

internal func dispatchEffectKernel(_ function: String, uniforms: some BitwiseCopyable, output: any MTLTexture, reads: [(any MTLTexture)?], graph: inout PassGraph) throws(RenderingError) {
    let inputs = reads.compactMap(\.self)
    try RenderingError.require(graph.commandQueue.device === output.device && inputs.allSatisfy { input in input.device === output.device }, .sameDevice)
    try RenderingError.require(output.textureType == .type2D, .textureType(output.textureType))
    try RenderingError.require(!output.isFramebufferOnly && (output.usage.isEmpty || output.usage.contains(.shaderWrite)), .textureUsage(output.usage))
    _ = try inputs.map { input throws(RenderingError) in
        try RenderingError.require(input.textureType == .type2D, .textureType(input.textureType))
        try RenderingError.require(!input.isFramebufferOnly && (input.usage.isEmpty || input.usage.contains(.shaderRead)), .textureUsage(input.usage))
    }
    try RenderingError.require(!inputs.contains { input in StorageIdentity.overlaps(input, output) }, .disjointStorage)
    let pipeline = try EffectLibrary.computePipeline(function, device: output.device)
    let constants = try graph.scratch.allocate(uniforms)
    let table = try graph.argumentTable(buffers: [.buffer(constants.buffer, offset: constants.offset)], textures: [output] + reads)
    let usages =
        [PassResourceUsage(resource: output, access: .write(stages: .dispatch)), PassResourceUsage(resource: constants.buffer, access: .read(stages: .dispatch))]
        + inputs.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) }
    let grid = MTLSize(width: output.width, height: output.height, depth: 1)
    let width = pipeline.threadExecutionWidth
    let threads = MTLSize(width: width, height: min(max(1, output.height), pipeline.maxTotalThreadsPerThreadgroup / width), depth: 1)
    try graph.computePass(label: function, usages: usages) { scope in
        scope.setComputePipelineState(pipeline)
        scope.setArgumentTable(table)
        scope.dispatchThreads(grid, threadsPerThreadgroup: threads)
    }
}
