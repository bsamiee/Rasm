internal import AppKit
public import CoreGraphics
public import Effects
internal import Foundation
@unsafe @preconcurrency public import Metal
public import MetalPipeline
public import Motion
@unsafe @preconcurrency public import QuartzCore
internal import ShaderLayout
public import SwiftUI
public import WindowLayout
internal import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

public struct RadialMenuPassFlags: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let reduceMotion = Self(rawValue: rasm_radial_menu_flags.reduce_motion.rawValue)
    public static let reduceTransparency = Self(rawValue: rasm_radial_menu_flags.reduce_transparency.rawValue)
    public static let hasSelection = Self(rawValue: rasm_radial_menu_flags.has_selection.rawValue)
    public static let fillRing = Self(rawValue: rasm_radial_menu_flags.fill_ring.rawValue)
    public static let centerSelected = Self(rawValue: rasm_radial_menu_flags.center_selected.rawValue)
}

public struct ZonePassFlags: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let hovered = Self(rawValue: rasm_zone_flags.hovered.rawValue)
    public static let active = Self(rawValue: rasm_zone_flags.active.rawValue)
    public static let spanned = Self(rawValue: rasm_zone_flags.spanned.rawValue)
    public static let highlighted = Self(rawValue: rasm_zone_flags.highlighted.rawValue)
    public static let reduceMotion = Self(rawValue: rasm_zone_flags.reduce_motion.rawValue)
    public static let reduceTransparency = Self(rawValue: rasm_zone_flags.reduce_transparency.rawValue)
    public static let continuousCorners = Self(rawValue: rasm_zone_flags.continuous_corners.rawValue)
}

public enum ZoneAppearance: UInt32, Hashable, CaseIterable, Codable, Sendable {
    case system = 0
    case glass = 1
    case custom = 2

    internal var shaderValue: rasm_zone_appearance {
        switch self {
            case .system: .system
            case .glass: .glass
            case .custom: .custom
        }
    }
}

public enum TilingGuideKind: UInt32, Hashable, CaseIterable, Codable, Sendable {
    case dropZone = 0
    case dwindleSplit = 1
    case snapStrip = 2
    case resizeSeam = 3
    case zoneDivider = 4

    internal var shaderValue: rasm_guide_kind {
        switch self {
            case .dropZone: .drop_zone
            case .dwindleSplit: .dwindle_split
            case .snapStrip: .snap_strip
            case .resizeSeam: .resize_seam
            case .zoneDivider: .zone_divider
        }
    }
}

public struct FocusBorderPassFlags: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let reduceMotion = Self(rawValue: rasm_border_flags.reduce_motion.rawValue)
    public static let reduceTransparency = Self(rawValue: rasm_border_flags.reduce_transparency.rawValue)
    public static let tabbedRail = Self(rawValue: rasm_border_flags.tabbed_rail.rawValue)
    public static let stackedRail = Self(rawValue: rasm_border_flags.stacked_rail.rawValue)
}

public enum FocusBorderStyle: UInt32, Hashable, CaseIterable, Codable, Sendable {
    case solid = 0
    case rotatingGradient = 1
    case aurora = 2
    case sheen = 3
    case ring = 4
    case glow = 5
    case dashed = 6
    case breathingGlow = 7
    case cornerBrackets = 8
    case neonPulse = 9
    case liquidShimmer = 10
    case chromaticRim = 11
    case magneticSnap = 12

    internal var shaderValue: rasm_border_style {
        switch self {
            case .solid: .solid
            case .rotatingGradient: .rotating_gradient
            case .aurora: .aurora
            case .sheen: .sheen
            case .ring: .ring
            case .glow: .glow
            case .dashed: .dashed
            case .breathingGlow: .breathing_glow
            case .cornerBrackets: .corner_brackets
            case .neonPulse: .neon_pulse
            case .liquidShimmer: .liquid_shimmer
            case .chromaticRim: .chromatic_rim
            case .magneticSnap: .magnetic_snap
        }
    }
}

public enum FocusBorderAlignment: UInt32, Hashable, CaseIterable, Codable, Sendable {
    case inside = 0
    case center = 1
    case outside = 2

    internal var shaderValue: rasm_border_alignment {
        switch self {
            case .inside: .inside
            case .center: .center
            case .outside: .outside
        }
    }
}

public struct WindowProxyPassFlags: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let hovered = Self(rawValue: rasm_window_proxy_flags.hovered.rawValue)
    public static let selected = Self(rawValue: rasm_window_proxy_flags.selected.rawValue)
    public static let reduceMotion = Self(rawValue: rasm_window_proxy_flags.reduce_motion.rawValue)
    public static let reduceTransparency = Self(rawValue: rasm_window_proxy_flags.reduce_transparency.rawValue)
    public static let continuousCorners = Self(rawValue: rasm_window_proxy_flags.continuous_corners.rawValue)
}

public enum WindowProxyMode: UInt32, Hashable, CaseIterable, Codable, Sendable {
    case card = 0
    case genie = 1
    case dissolve = 2
    case burn = 3
    case wipe = 4
    case pixelate = 5
    case circle = 6
    case edgePeek = 7

    internal var shaderValue: rasm_window_proxy_mode {
        switch self {
            case .card: .card
            case .genie: .genie
            case .dissolve: .dissolve
            case .burn: .burn
            case .wipe: .wipe
            case .pixelate: .pixelate
            case .circle: .circle
            case .edgePeek: .edge_peek
        }
    }
}

public enum OverlayEdgeDirection: UInt32, Hashable, CaseIterable, Codable, Sendable {
    case bottom = 0
    case top = 1
    case left = 2
    case right = 3

    public init(_ edge: LayoutEdge) {
        self =
            switch edge {
                case .minX: .left
                case .maxX: .right
                case .minY: .top
                case .maxY: .bottom
            }
    }

    internal var shaderValue: rasm_edge_direction {
        switch self {
            case .bottom: .bottom
            case .top: .top
            case .left: .left
            case .right: .right
        }
    }
}

public enum HUDShaderPass: Hashable, Sendable {
    case radialMenu
    case zoneQuad(appearance: ZoneAppearance?)
    case zoneField(appearance: ZoneAppearance?)
    case tilingGuide(kind: TilingGuideKind?)
    case focusBorder(style: FocusBorderStyle?, glowEnabled: Bool?)
    case windowProxy(mode: WindowProxyMode?)

    public var entryPoints: (vertex: String, fragment: String) {
        switch self {
            case .radialMenu:
                ("radial_menu_vertex", "radial_menu_fragment")
            case .zoneQuad:
                ("zone_quad_vertex", "zone_overlay_fragment")
            case .zoneField:
                ("zone_field_vertex", "zone_field_fragment")
            case .tilingGuide:
                ("tiling_guide_vertex", "tiling_guide_fragment")
            case .focusBorder:
                ("focus_border_vertex", "focus_border_fragment")
            case .windowProxy:
                ("window_proxy_vertex", "window_proxy_fragment")
        }
    }

    public var label: String {
        switch self {
            case .radialMenu: "WindowHUD.RadialMenu"
            case .zoneQuad: "WindowHUD.ZoneQuad"
            case .zoneField: "WindowHUD.ZoneField"
            case .tilingGuide: "WindowHUD.TilingGuide"
            case .focusBorder: "WindowHUD.FocusBorder"
            case .windowProxy: "WindowHUD.WindowProxy"
        }
    }

    public func makeFunctionConstants() -> FunctionConstants? {
        switch self {
            case .radialMenu:
                nil
            case .zoneQuad(let appearance), .zoneField(let appearance):
                appearance.map { mode in HUDFunctionConstants.uint(mode.shaderValue.rawValue, at: 0) }
            case .tilingGuide(let kind):
                kind.map { value in HUDFunctionConstants.uint(value.shaderValue.rawValue, at: 1) }
            case .focusBorder(let style, let glowEnabled):
                HUDFunctionConstants.focusBorder(style: style, glowEnabled: glowEnabled)
            case .windowProxy(let mode):
                mode.map { value in HUDFunctionConstants.uint(value.shaderValue.rawValue, at: 0) }
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct HUDOverlayViewport: Equatable, Hashable, Sendable {
    public let size: CGSize
    public let pixelScale: Float

    public init(size: CGSize, pixelScale: Float = 2) {
        self.size = size
        self.pixelScale = pixelScale.isFinite && pixelScale > 0 ? pixelScale : 1
    }

    public init(drawableSize: CGSize, pointSize: CGSize) {
        let safeWidth = max(pointSize.width, 1)
        let scale = drawableSize.width > 0 ? Float(drawableSize.width / safeWidth) : 2
        self.init(size: pointSize, pixelScale: scale)
    }

    internal var abi: rasm_overlay_viewport {
        let safeW = Float(max(size.width, 1))
        let safeH = Float(max(size.height, 1))
        return rasm_overlay_viewport(
            inv_size: SIMD2(1 / safeW, 1 / safeH),
            pixel_scale: pixelScale,
            inv_pixel_scale: 1 / pixelScale,
        )
    }
}

public struct RadialMenuPassInput: Equatable, Sendable {
    public let viewport: HUDOverlayViewport
    public let primaryColor: SIMD4<Float>
    public let secondaryColor: SIMD4<Float>
    public let borderColor: SIMD4<Float>
    public let glowColor: SIMD4<Float>
    public let center: SIMD2<Float>
    public let pointer: SIMD2<Float>
    public let sectorAxis: SIMD2<Float>
    public let sectorArc: SIMD2<Float>
    public let time: Float
    public let progress: Float
    public let innerRadius: Float
    public let outerRadius: Float
    public let cornerRadius: Float
    public let borderWidth: Float
    public let deadzoneRadius: Float
    public let ringStepWidth: Float
    public let rimIntensity: Float
    public let rippleAmplitude: Float
    public let hdrBoost: Float
    public let entryScale: Float
    public let ringIndex: UInt32
    public let maxVisitedRing: UInt32
    public let segmentCount: UInt32
    public let flags: RadialMenuPassFlags

    public init(
        viewport: HUDOverlayViewport,
        primaryColor: SIMD4<Float>,
        secondaryColor: SIMD4<Float>,
        borderColor: SIMD4<Float>,
        glowColor: SIMD4<Float>,
        center: SIMD2<Float>,
        pointer: SIMD2<Float>,
        sectorAxis: SIMD2<Float>,
        sectorArc: SIMD2<Float>,
        innerRadius: Float,
        outerRadius: Float,
        cornerRadius: Float,
        borderWidth: Float,
        deadzoneRadius: Float,
        ringStepWidth: Float,
        rimIntensity: Float,
        rippleAmplitude: Float,
        time: Float = 0,
        progress: Float = 1,
        hdrBoost: Float = 0,
        entryScale: Float = 0.84,
        ringIndex: UInt32 = 0,
        maxVisitedRing: UInt32 = 0,
        segmentCount: UInt32 = 48,
        flags: RadialMenuPassFlags = [],
    ) {
        self.viewport = viewport
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
        self.borderColor = borderColor
        self.glowColor = glowColor
        self.center = center
        self.pointer = pointer
        self.sectorAxis = sectorAxis
        self.sectorArc = sectorArc
        self.time = time
        self.progress = progress
        self.innerRadius = innerRadius
        self.outerRadius = outerRadius
        self.cornerRadius = cornerRadius
        self.borderWidth = borderWidth
        self.deadzoneRadius = deadzoneRadius
        self.ringStepWidth = ringStepWidth
        self.rimIntensity = rimIntensity
        self.rippleAmplitude = rippleAmplitude
        self.hdrBoost = hdrBoost
        self.entryScale = entryScale
        self.ringIndex = ringIndex
        self.maxVisitedRing = maxVisitedRing
        self.segmentCount = max(segmentCount, 3)
        self.flags = flags
    }

    public var vertexCount: Int {
        Int(segmentCount + 1) * 2
    }

    internal var abi: rasm_radial_menu_uniforms {
        rasm_radial_menu_uniforms(
            viewport: viewport.abi,
            primary_color: primaryColor,
            secondary_color: secondaryColor,
            border_color: borderColor,
            glow_color: glowColor,
            center: center,
            pointer: pointer,
            sector_axis: sectorAxis,
            sector_arc: sectorArc,
            time: time,
            progress: progress,
            inner_radius: innerRadius,
            outer_radius: outerRadius,
            corner_radius: cornerRadius,
            border_width: borderWidth,
            deadzone_radius: deadzoneRadius,
            ring_step_width: ringStepWidth,
            rim_intensity: rimIntensity,
            ripple_amplitude: rippleAmplitude,
            hdr_boost: hdrBoost,
            entry_scale: entryScale,
            ring_index: ringIndex,
            max_visited_ring: maxVisitedRing,
            segment_count: segmentCount,
            flags: rasm_radial_menu_flags(rawValue: flags.rawValue),
        )
    }
}

public struct ZoneInstanceInput: Equatable, Sendable {
    public let bounds: CGRect
    public let cornerRadii: BezelRadii
    public let fillColor: SIMD4<Float>
    public let accentColor: SIMD4<Float>
    public let borderColor: SIMD4<Float>
    public let borderWidth: Float
    public let glowRadius: Float
    public let sensitivityHalo: Float
    public let haloWidth: Float
    public let progress: Float
    public let flags: ZonePassFlags
    public let shadowOffset: SIMD2<Float>

    public init(
        bounds: CGRect,
        fillColor: SIMD4<Float>,
        accentColor: SIMD4<Float>,
        borderColor: SIMD4<Float>,
        cornerRadii: BezelRadii = .uniform(12),
        borderWidth: Float = 1,
        glowRadius: Float = 8,
        sensitivityHalo: Float = 0,
        haloWidth: Float = 1,
        progress: Float = 1,
        flags: ZonePassFlags = [.continuousCorners],
        shadowOffset: SIMD2<Float> = .zero,
    ) {
        self.bounds = bounds
        self.cornerRadii = cornerRadii
        self.fillColor = fillColor
        self.accentColor = accentColor
        self.borderColor = borderColor
        self.borderWidth = borderWidth
        self.glowRadius = glowRadius
        self.sensitivityHalo = sensitivityHalo
        self.haloWidth = haloWidth
        self.progress = progress
        self.flags = flags
        self.shadowOffset = shadowOffset
    }

    internal var abi: rasm_zone_instance {
        rasm_zone_instance(
            bounds: bounds.overlayBounds,
            corner_radii: cornerRadii.overlayRadii,
            fill_color: fillColor,
            accent_color: accentColor,
            border_color: borderColor,
            border_width: borderWidth,
            glow_radius: glowRadius,
            sensitivity_halo: sensitivityHalo,
            halo_width: haloWidth,
            progress: progress,
            state_flags: rasm_zone_flags(rawValue: flags.rawValue),
            shadow_offset: shadowOffset,
        )
    }
}

public struct ZonePassInput: Equatable, Sendable {
    public let viewport: HUDOverlayViewport
    public let glowColor: SIMD4<Float>
    public let shadowColor: SIMD4<Float>
    public let morphK: Float
    public let shadowFeather: Float
    public let hdrBoost: Float
    public let glassRimIntensity: Float
    public let zoneOffset: UInt32
    public let appearance: ZoneAppearance
    public let flags: ZonePassFlags
    public let instances: [ZoneInstanceInput]

    public init(
        viewport: HUDOverlayViewport,
        glowColor: SIMD4<Float>,
        shadowColor: SIMD4<Float>,
        instances: [ZoneInstanceInput],
        morphK: Float = 24,
        shadowFeather: Float = 10,
        hdrBoost: Float = 0.15,
        glassRimIntensity: Float = 0.25,
        zoneOffset: UInt32 = 0,
        appearance: ZoneAppearance = .glass,
        flags: ZonePassFlags = [.continuousCorners],
    ) {
        self.viewport = viewport
        self.glowColor = glowColor
        self.shadowColor = shadowColor
        self.morphK = morphK
        self.shadowFeather = shadowFeather
        self.hdrBoost = hdrBoost
        self.glassRimIntensity = glassRimIntensity
        self.zoneOffset = zoneOffset
        self.appearance = appearance
        self.flags = flags
        self.instances = instances
    }

    internal var abi: rasm_zone_pass_uniforms {
        let safeOffset = min(Int(zoneOffset), instances.count)
        return rasm_zone_pass_uniforms(
            viewport: viewport.abi,
            glow_color: glowColor,
            shadow_color: shadowColor,
            morph_k: morphK,
            shadow_feather: shadowFeather,
            hdr_boost: hdrBoost,
            glass_rim_intensity: glassRimIntensity,
            zone_offset: UInt32(safeOffset),
            zone_count: UInt32(instances.count - safeOffset),
            appearance: appearance.shaderValue,
            flags: rasm_zone_flags(rawValue: flags.rawValue),
        )
    }
}

public struct TilingGuideInstanceInput: Equatable, Sendable {
    public let bounds: CGRect
    public let primaryColor: SIMD4<Float>
    public let secondaryColor: SIMD4<Float>
    public let pointer: SIMD2<Float>
    public let lineWidth: Float
    public let centerRatio: Float
    public let cornerRadius: Float
    public let progress: Float
    public let kind: TilingGuideKind
    public let activeSector: UInt32

    public init(
        bounds: CGRect,
        primaryColor: SIMD4<Float>,
        secondaryColor: SIMD4<Float>,
        pointer: SIMD2<Float>,
        kind: TilingGuideKind,
        lineWidth: Float = 1.5,
        centerRatio: Float = 0.28,
        cornerRadius: Float = 12,
        progress: Float = 1,
        activeSector: UInt32 = 0,
    ) {
        self.bounds = bounds
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
        self.pointer = pointer
        self.lineWidth = lineWidth
        self.centerRatio = centerRatio
        self.cornerRadius = cornerRadius
        self.progress = progress
        self.kind = kind
        self.activeSector = activeSector
    }

    internal var abi: rasm_tiling_guide_instance {
        rasm_tiling_guide_instance(
            bounds: bounds.overlayBounds,
            primary_color: primaryColor,
            secondary_color: secondaryColor,
            pointer: pointer,
            line_width: lineWidth,
            center_ratio: centerRatio,
            corner_radius: cornerRadius,
            progress: progress,
            kind: kind.shaderValue,
            active_sector: activeSector,
        )
    }
}

public struct FocusBorderInstanceInput: Equatable, Sendable {
    public let bounds: CGRect
    public let cornerRadii: BezelRadii
    public let primaryColor: SIMD4<Float>
    public let secondaryColor: SIMD4<Float>
    public let glowColor: SIMD4<Float>
    public let thickness: Float
    public let glowRadius: Float
    public let progress: Float
    public let animationSpeed: Float
    public let railOffset: Float
    public let railSpan: Float
    public let alignment: FocusBorderAlignment
    public let flags: FocusBorderPassFlags

    public init(
        bounds: CGRect,
        cornerRadii: BezelRadii,
        primaryColor: SIMD4<Float>,
        secondaryColor: SIMD4<Float>,
        glowColor: SIMD4<Float>,
        thickness: Float = 2,
        glowRadius: Float = 0,
        progress: Float = 1,
        animationSpeed: Float = 1,
        railOffset: Float = 0,
        railSpan: Float = 0,
        alignment: FocusBorderAlignment = .outside,
        flags: FocusBorderPassFlags = [],
    ) {
        self.bounds = bounds
        self.cornerRadii = cornerRadii
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
        self.glowColor = glowColor
        self.thickness = thickness
        self.glowRadius = glowRadius
        self.progress = progress
        self.animationSpeed = animationSpeed
        self.railOffset = railOffset
        self.railSpan = railSpan
        self.alignment = alignment
        self.flags = flags
    }

    internal var abi: rasm_focus_border_instance {
        rasm_focus_border_instance(
            bounds: bounds.overlayBounds,
            corner_radii: cornerRadii.overlayRadii,
            primary_color: primaryColor,
            secondary_color: secondaryColor,
            glow_color: glowColor,
            thickness: thickness,
            glow_radius: glowRadius,
            progress: progress,
            animation_speed: animationSpeed,
            rail_offset: railOffset,
            rail_span: railSpan,
            alignment: alignment.shaderValue,
            flags: rasm_border_flags(rawValue: flags.rawValue),
        )
    }
}

public struct FocusBorderPassInput: Equatable, Sendable {
    public let viewport: HUDOverlayViewport
    public let time: Float
    public let hdrBoost: Float
    public let railWidth: Float
    public let sheenWidth: Float
    public let style: FocusBorderStyle
    public let flags: FocusBorderPassFlags
    public let instances: [FocusBorderInstanceInput]

    public init(
        viewport: HUDOverlayViewport,
        instances: [FocusBorderInstanceInput],
        time: Float = 0,
        hdrBoost: Float = 0.15,
        railWidth: Float = 3,
        sheenWidth: Float = 0.2,
        style: FocusBorderStyle = .solid,
        flags: FocusBorderPassFlags = [],
    ) {
        self.viewport = viewport
        self.time = time
        self.hdrBoost = hdrBoost
        self.railWidth = railWidth
        self.sheenWidth = sheenWidth
        self.style = style
        self.flags = flags
        self.instances = instances
    }

    internal var abi: rasm_focus_border_uniforms {
        rasm_focus_border_uniforms(
            viewport: viewport.abi,
            time: time,
            hdr_boost: hdrBoost,
            rail_width: railWidth,
            sheen_width: sheenWidth,
            style: style.shaderValue,
            flags: rasm_border_flags(rawValue: flags.rawValue),
        )
    }
}

public struct WindowProxyInstanceInput: Equatable, Sendable {
    public let bounds: CGRect
    public let targetBounds: CGRect
    public let uvBounds: CGRect
    public let cornerRadii: BezelRadii
    public let progress: Float
    public let opacity: Float
    public let pixelBlockSize: Float
    public let edgePeekExtent: Float
    public let feather: Float
    public let shadowPad: Float
    public let edge: OverlayEdgeDirection
    public let flags: WindowProxyPassFlags

    public init(
        bounds: CGRect,
        targetBounds: CGRect,
        progress: Float,
        uvBounds: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        cornerRadii: BezelRadii = .uniform(12),
        opacity: Float = 1,
        pixelBlockSize: Float = 6,
        edgePeekExtent: Float = 12,
        feather: Float = 0.18,
        shadowPad: Float = 12,
        edge: OverlayEdgeDirection = .bottom,
        flags: WindowProxyPassFlags = [.continuousCorners],
    ) {
        self.bounds = bounds
        self.targetBounds = targetBounds
        self.uvBounds = uvBounds
        self.cornerRadii = cornerRadii
        self.progress = progress
        self.opacity = opacity
        self.pixelBlockSize = pixelBlockSize
        self.edgePeekExtent = edgePeekExtent
        self.feather = feather
        self.shadowPad = shadowPad
        self.edge = edge
        self.flags = flags
    }

    internal var abi: rasm_window_proxy_instance {
        rasm_window_proxy_instance(
            bounds: bounds.overlayBounds,
            target_bounds: targetBounds.overlayBounds,
            uv_bounds: uvBounds.overlayBounds,
            corner_radii: cornerRadii.overlayRadii,
            progress: progress,
            opacity: opacity,
            pixel_block_size: pixelBlockSize,
            edge_peek_extent: edgePeekExtent,
            feather: feather,
            shadow_pad: shadowPad,
            edge: edge.shaderValue,
            flags: rasm_window_proxy_flags(rawValue: flags.rawValue),
        )
    }
}

public struct WindowProxyPassInput: Equatable, Sendable {
    public let viewport: HUDOverlayViewport
    public let rimColor: SIMD4<Float>
    public let shadowColor: SIMD4<Float>
    public let burnColor: SIMD4<Float>
    public let shadowFeather: Float
    public let rimWidth: Float
    public let hdrBoost: Float
    public let burnEmberWidth: Float
    public let shadowOffset: SIMD2<Float>
    public let mode: WindowProxyMode
    public let flags: WindowProxyPassFlags
    public let instances: [WindowProxyInstanceInput]

    public init(
        viewport: HUDOverlayViewport,
        rimColor: SIMD4<Float>,
        shadowColor: SIMD4<Float>,
        burnColor: SIMD4<Float>,
        mode: WindowProxyMode,
        instances: [WindowProxyInstanceInput],
        shadowFeather: Float = 8,
        rimWidth: Float = 1.5,
        hdrBoost: Float = 0.15,
        burnEmberWidth: Float = 1.5,
        shadowOffset: SIMD2<Float> = SIMD2(0, 2),
        flags: WindowProxyPassFlags = [.continuousCorners],
    ) {
        self.viewport = viewport
        self.rimColor = rimColor
        self.shadowColor = shadowColor
        self.burnColor = burnColor
        self.shadowFeather = shadowFeather
        self.rimWidth = rimWidth
        self.hdrBoost = hdrBoost
        self.burnEmberWidth = burnEmberWidth
        self.shadowOffset = shadowOffset
        self.mode = mode
        self.flags = flags
        self.instances = instances
    }

    internal var abi: rasm_window_proxy_uniforms {
        rasm_window_proxy_uniforms(
            viewport: viewport.abi,
            rim_color: rimColor,
            shadow_color: shadowColor,
            burn_color: burnColor,
            shadow_feather: shadowFeather,
            rim_width: rimWidth,
            hdr_boost: hdrBoost,
            burn_ember_width: burnEmberWidth,
            shadow_offset: shadowOffset,
            mode: mode.shaderValue,
            flags: rasm_window_proxy_flags(rawValue: flags.rawValue),
        )
    }
}

private struct HUDRenderPipelineKey: Hashable {
    let deviceID: ObjectIdentifier
    let pass: HUDShaderPass
    let pixelFormatRawValue: UInt
    let reflectionRawValue: UInt
}

private struct HUDOverlayBindingLayout: ShaderBindingLayout {
    struct Parameters {
        let uniformAddress: MTLGPUAddress
        let instanceAddress: MTLGPUAddress?
        let texture: (any MTLTexture)?
    }

    static let tableSizes = ArgumentTableSizes(buffers: 2, textures: 1)

    static func bind(
        _ parameters: borrowing Parameters,
        into table: borrowing ArgumentTableWriter,
        scratch _: inout ScratchArena,
        residency: inout RecordingResidency,
    ) throws(MetalPipelineError) {
        table.setAddress(parameters.uniformAddress, at: 0)
        if let address = parameters.instanceAddress {
            table.setAddress(address, at: 1)
        }
        if let texture = parameters.texture {
            table.setTexture(texture, at: 0, residency: &residency)
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class HUDPipelineRegistry {
    public static let shared = HUDPipelineRegistry()

    private var libraries: [ObjectIdentifier: PipelineLibrary] = [:]
    private var pipelines: [HUDRenderPipelineKey: any MTLRenderPipelineState] = [:]
    private var inFlight: [HUDRenderPipelineKey: Task<Void, Never>] = [:]
    public private(set) var lastCompilationError: MetalPipelineError?

    public init() {}

    public func library(for device: any MTLDevice) throws(MetalPipelineError) -> PipelineLibrary {
        let identifier = ObjectIdentifier(device)
        if let existing = libraries[identifier] {
            return existing
        }
        let created = try PipelineLibrary(device: device)
        libraries[identifier] = created
        return created
    }

    public func cachedPipeline(
        for pass: HUDShaderPass,
        pixelFormat: MTLPixelFormat,
        device: any MTLDevice,
        reflection: MTL4ShaderReflection = [],
    ) -> (any MTLRenderPipelineState)? {
        guard device.supportsFamily(.metal4) else { return nil }
        let key = HUDRenderPipelineKey(
            deviceID: ObjectIdentifier(device),
            pass: pass,
            pixelFormatRawValue: pixelFormat.rawValue,
            reflectionRawValue: reflection.rawValue,
        )
        if let cached = pipelines[key] {
            return cached
        }
        if inFlight[key] == nil {
            inFlight[key] = Task<Void, Never> { [weak self] in
                guard let self else { return }
                do throws(MetalPipelineError) {
                    _ = try await prewarm(pass, pixelFormat: pixelFormat, device: device, reflection: reflection)
                } catch {
                    lastCompilationError = error
                }
                inFlight.removeValue(forKey: key)
            }
        }
        return nil
    }

    public func prewarm(
        _ pass: HUDShaderPass,
        pixelFormat: MTLPixelFormat,
        device: any MTLDevice,
        reflection: MTL4ShaderReflection = [],
    ) async throws(MetalPipelineError) -> any MTLRenderPipelineState {
        let key = HUDRenderPipelineKey(
            deviceID: ObjectIdentifier(device),
            pass: pass,
            pixelFormatRawValue: pixelFormat.rawValue,
            reflectionRawValue: reflection.rawValue,
        )
        if let cached = pipelines[key] {
            return cached
        }
        let pipelineLibrary = try library(for: device)
        let entry = pass.entryPoints
        let constants = pass.makeFunctionConstants()
        let pipeline = try await pipelineLibrary.renderPipeline(
            vertexFunction: entry.vertex,
            fragmentFunction: entry.fragment,
            colorPixelFormats: [pixelFormat],
            blendModes: [.premultipliedAlpha],
            functionConstants: constants,
            reflection: reflection,
        )
        pipelines[key] = pipeline
        return pipeline
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum HUDFunctionConstants: Sendable {
    public static func uint(_ value: UInt32, at index: Int) -> FunctionConstants {
        FunctionConstants([index: .uint32(value)])
    }

    public static func focusBorder(style: FocusBorderStyle?, glowEnabled: Bool?) -> FunctionConstants? {
        let values = [
            0: style.map { selected in FunctionConstantValue.uint32(selected.shaderValue.rawValue) },
            1: glowEnabled.map(FunctionConstantValue.bool),
        ].compactMapValues { $0 }
        return values.isEmpty ? nil : FunctionConstants(values)
    }
}

public enum HUDPasses: Sendable {
    public static func makeSurfaceConfiguration(
        preferredFrameRate: Float = 120,
        frameBudgetSeconds: TimeInterval = 0.008,
    ) -> MetalSurfaceConfiguration {
        MetalSurfaceConfiguration(
            preferredMinimumFrameRate: min(80, preferredFrameRate),
            preferredMaximumFrameRate: preferredFrameRate,
            preferredFrameRate: preferredFrameRate,
            frameBudgetSeconds: frameBudgetSeconds,
        )
    }

    public static func makeRenderPassDescriptor(
        for target: any MTLTexture,
        loadAction: MTLLoadAction = .clear,
    ) -> MTL4RenderPassDescriptor {
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.colorAttachments[0].texture = target
        descriptor.colorAttachments[0].loadAction = loadAction
        descriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        descriptor.colorAttachments[0].storeAction = .store
        return descriptor
    }

    public static func encodeRadialMenu(
        _ input: RadialMenuPassInput,
        pipeline: any MTLRenderPipelineState,
        target: any MTLTexture,
        into graph: inout PassGraph,
        loadAction: MTLLoadAction = .clear,
    ) throws(MetalPipelineError) {
        try encodeOverlayPass(
            uniforms: input.abi,
            instances: [UInt32](),
            texture: nil,
            vertexCount: input.vertexCount,
            instanceCount: 1,
            pipeline: pipeline,
            target: target,
            loadAction: loadAction,
            label: HUDShaderPass.radialMenu.label,
            into: &graph,
        )
    }

    public static func encodeZoneOverlay(
        _ input: ZonePassInput,
        spannedField: Bool,
        pipeline: any MTLRenderPipelineState,
        target: any MTLTexture,
        into graph: inout PassGraph,
        loadAction: MTLLoadAction = .clear,
    ) throws(MetalPipelineError) {
        guard !input.instances.isEmpty else { return }
        let pass: HUDShaderPass = spannedField ? .zoneField(appearance: input.appearance) : .zoneQuad(appearance: input.appearance)
        try encodeOverlayPass(
            uniforms: input.abi,
            instances: input.instances.map(\.abi),
            texture: nil,
            vertexCount: 4,
            instanceCount: spannedField ? 1 : input.instances.count,
            pipeline: pipeline,
            target: target,
            loadAction: loadAction,
            label: pass.label,
            into: &graph,
        )
    }

    public static func encodeTilingGuides(
        viewport: HUDOverlayViewport,
        guides: [TilingGuideInstanceInput],
        pipeline: any MTLRenderPipelineState,
        target: any MTLTexture,
        into graph: inout PassGraph,
        loadAction: MTLLoadAction = .clear,
    ) throws(MetalPipelineError) {
        guard !guides.isEmpty else { return }
        let uniforms = rasm_zone_pass_uniforms(
            viewport: viewport.abi,
            glow_color: .zero,
            shadow_color: .zero,
            morph_k: 0,
            shadow_feather: 0,
            hdr_boost: 0,
            glass_rim_intensity: 0,
            zone_offset: 0,
            zone_count: 0,
            appearance: .system,
            flags: rasm_zone_flags(rawValue: 0),
        )
        try encodeOverlayPass(
            uniforms: uniforms,
            instances: guides.map(\.abi),
            texture: nil,
            vertexCount: 4,
            instanceCount: guides.count,
            pipeline: pipeline,
            target: target,
            loadAction: loadAction,
            label: HUDShaderPass.tilingGuide(kind: guides.first?.kind).label,
            into: &graph,
        )
    }

    public static func encodeFocusBorders(
        _ input: FocusBorderPassInput,
        pipeline: any MTLRenderPipelineState,
        target: any MTLTexture,
        into graph: inout PassGraph,
        loadAction: MTLLoadAction = .clear,
    ) throws(MetalPipelineError) {
        guard !input.instances.isEmpty else { return }
        try encodeOverlayPass(
            uniforms: input.abi,
            instances: input.instances.map(\.abi),
            texture: nil,
            vertexCount: 10,
            instanceCount: input.instances.count,
            pipeline: pipeline,
            target: target,
            loadAction: loadAction,
            label: HUDShaderPass.focusBorder(style: input.style, glowEnabled: nil).label,
            into: &graph,
        )
    }

    public static func encodeWindowProxies(
        _ input: WindowProxyPassInput,
        texture: (any MTLTexture)?,
        pipeline: any MTLRenderPipelineState,
        target: any MTLTexture,
        into graph: inout PassGraph,
        loadAction: MTLLoadAction = .clear,
    ) throws(MetalPipelineError) {
        guard !input.instances.isEmpty else { return }
        try encodeOverlayPass(
            uniforms: input.abi,
            instances: input.instances.map(\.abi),
            texture: texture,
            vertexCount: 4,
            instanceCount: input.instances.count,
            pipeline: pipeline,
            target: target,
            loadAction: loadAction,
            label: HUDShaderPass.windowProxy(mode: input.mode).label,
            into: &graph,
        )
    }

    private static func encodeOverlayPass<Uniforms: BitwiseCopyable, Instance: BitwiseCopyable>(
        uniforms: Uniforms,
        instances: [Instance],
        texture: (any MTLTexture)?,
        vertexCount: Int,
        instanceCount: Int,
        pipeline: any MTLRenderPipelineState,
        target: any MTLTexture,
        loadAction: MTLLoadAction,
        label: String,
        into graph: inout PassGraph,
    ) throws(MetalPipelineError) {
        let uniformSlice = try graph.scratch.allocate(uniforms)
        let instanceAddress: MTLGPUAddress? =
            if instances.isEmpty {
                nil
            } else {
                try graph.scratch.allocate(instances.span).gpuAddress
            }
        let table = try graph.bindLayout(
            HUDOverlayBindingLayout.self,
            parameters: HUDOverlayBindingLayout.Parameters(
                uniformAddress: uniformSlice.gpuAddress,
                instanceAddress: instanceAddress,
                texture: texture,
            ),
        )
        let descriptor = makeRenderPassDescriptor(for: target, loadAction: loadAction)
        let targetAccess: ResourceAccess = loadAction == .load ? .readWrite(stages: .fragment) : .write(stages: .fragment)
        let usages =
            [PassResourceUsage(resource: ResourceID(target), access: targetAccess)]
            + (texture.map { [PassResourceUsage(resource: ResourceID($0), access: .read(stages: .fragment))] } ?? [])
        try graph.renderPass(
            descriptor: descriptor,
            label: label,
            usages: usages,
        ) { pass in
            pass.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(target.width), height: Double(target.height), znear: 0, zfar: 1))
            pass.setScissorRect(MTLScissorRect(x: 0, y: 0, width: target.width, height: target.height))
            pass.setRenderPipelineState(pipeline)
            pass.setArgumentTable(table, atStages: [.vertex, .fragment])
            pass.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: vertexCount, instanceCount: instanceCount)
        }
    }
}

internal extension PanelProfile {
    static func hudOverlay(
        level: PanelWindowLevel = .floating,
        glassStyle: SurfaceGlassStyle? = nil,
        cornerPolicy: SurfaceCornerPolicy? = nil,
        interactive: Bool = false,
    ) -> Self {
        var profile = PanelArchetype.hud.profile
        profile.level = level
        profile.constrainToVisibleFrame = false
        profile.chrome.glassStyle = glassStyle
        profile.chrome.hasShadow = false
        if let cornerPolicy {
            profile.chrome.cornerPolicy = cornerPolicy
        }
        if interactive {
            profile.ignoresMouseEvents = false
            profile.prefersMouseMovedEvents = true
            profile.usesFirstMouse = true
        }
        return profile
    }
}

@MainActor
internal extension SurfacePanel {
    func presentOrUpdate(frame: CGRect, referenceScreen: NSScreen? = nil) {
        if isPresented {
            updateFrame(at: .frame(frame), size: frame.size, referenceScreen: referenceScreen)
        } else {
            show(at: .frame(frame), size: frame.size, referenceScreen: referenceScreen)
        }
    }
}

internal extension CGRect {
    var overlayBounds: SIMD4<Float> {
        SIMD4(Float(minX), Float(minY), Float(width), Float(height))
    }

    func flippedTopLeft(in container: CGRect) -> CGRect {
        CGRect(
            x: minX - container.minX,
            y: container.maxY - maxY,
            width: width,
            height: height,
        )
    }
}

private extension BezelRadii {
    var overlayRadii: SIMD4<Float> {
        SIMD4(Float(topLeading), Float(topTrailing), Float(bottomLeading), Float(bottomTrailing))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct HUDMetalCanvas: View {
    private let configuration: MetalSurfaceConfiguration
    private let renderActivity: RenderActivity?
    private let encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(MetalPipelineError) -> Void

    public init(
        configuration: MetalSurfaceConfiguration = HUDPasses.makeSurfaceConfiguration(),
        renderActivity: RenderActivity? = nil,
        encoder: @escaping @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(MetalPipelineError) -> Void,
    ) {
        self.configuration = configuration
        self.renderActivity = renderActivity
        self.encoder = encoder
    }

    public var body: some View {
        MetalSurface(configuration: configuration, encoder: encoder)
            .renderActivity(renderActivity ?? .active)
    }
}
