import AppKit
public import SwiftUI
import simd

// --- [CONSTANTS] -----------------------------------------------------------------------

private let sRGBLuminanceWeights = SIMD3<Double>(0.2126, 0.7152, 0.0722)
private let contrastLuminanceOffset = 0.05

// --- [MODELS] --------------------------------------------------------------------------

public struct InterfacePalette: Sendable, Equatable {
    // --- [ROLES]

    public enum Role: String, CaseIterable, Codable, CodingKeyRepresentable, Sendable {
        case canvas
        case surface
        case raisedSurface
        case primary
        case secondary
        case disabled
        case border
        case accent
        case selection
        case success
        case warning
        case destructive
        case info

        fileprivate var systemColor: Color {
            switch self {
                case .canvas: Color(nsColor: .textBackgroundColor)
                case .surface: Color(nsColor: .controlBackgroundColor)
                case .raisedSurface: Color(nsColor: .windowBackgroundColor)
                case .primary: Color(nsColor: .labelColor)
                case .secondary: Color(nsColor: .secondaryLabelColor)
                case .disabled: Color(nsColor: .disabledControlTextColor)
                case .border: Color(nsColor: .separatorColor)
                case .accent: .accentColor
                case .selection: Color(nsColor: .selectedContentBackgroundColor)
                case .success: Color(nsColor: .systemGreen)
                case .warning: Color(nsColor: .systemOrange)
                case .destructive: Color(nsColor: .systemRed)
                case .info: Color(nsColor: .systemBlue)
            }
        }
    }

    // --- [COLORS]

    private var overrides: [Role: Color]

    public init(_ overrides: [Role: Color] = [:]) {
        self.overrides = overrides
    }

    public subscript(role: Role) -> Color {
        get { overrides[role] ?? role.systemColor }
        set { overrides[role] = newValue }
    }

    public var canvas: Color { self[.canvas] }
    public var surface: Color { self[.surface] }
    public var raisedSurface: Color { self[.raisedSurface] }
    public var primary: Color { self[.primary] }
    public var secondary: Color { self[.secondary] }
    public var border: Color { self[.border] }
    public var accent: Color { self[.accent] }
    public var selection: Color { self[.selection] }

    public var accentOverride: Color? {
        get { overrides[.accent] }
        set { overrides[.accent] = newValue }
    }

    // --- [CONTRAST]

    public enum Contrast: Sendable {
        case text
        case graphic
    }

    public func foreground(
        _ preferred: Color,
        on background: Color,
        in environment: EnvironmentValues,
        for purpose: Contrast = .text,
        over backdrop: Color? = nil,
    ) -> Color {
        let fill = background.resolve(in: environment)
        let ground: Color.Resolved
        if fill.opacity >= 1 {
            ground = fill
        } else if let backing = backdrop?.resolve(in: environment), backing.opacity >= 1 {
            ground = fill.composited(over: backing)
        } else {
            return preferred
        }
        return foreground(preferred, onOpaque: ground, in: environment, for: purpose)
    }

    func foreground(
        _ preferred: Color,
        onOpaque ground: Color.Resolved,
        in environment: EnvironmentValues,
        for purpose: Contrast = .text,
    ) -> Color {
        let target: Double =
            switch (purpose, environment.colorSchemeContrast) {
                case (.text, .increased): 7
                case (.text, _), (.graphic, .increased): 4.5
                case (.graphic, _): 3
            }
        let ink = preferred.resolve(in: environment)
        let visible = ink.composited(over: ground)
        if let adjusted = visible.adjustedContrast(against: ground, minimum: target) {
            return Color(adjusted)
        }
        return ink.opacity >= 1 ? preferred : Color(visible)
    }

    func opaque(_ color: Color, in environment: EnvironmentValues, over backdrop: Color? = nil) -> Color.Resolved {
        let ground = color.resolve(in: environment)
        guard ground.opacity < 1 else { return ground }
        let resolvedBackdrop = backdrop?.resolve(in: environment)
        if let resolvedBackdrop, resolvedBackdrop.opacity >= 1 {
            return ground.composited(over: resolvedBackdrop)
        }
        let window = Color(nsColor: .windowBackgroundColor).resolve(in: environment)
        let base = window.opacity >= 1 ? window : window.composited(over: (environment.colorScheme == .dark ? Color.black : .white).resolve(in: environment))
        return ground.composited(over: resolvedBackdrop?.composited(over: base) ?? base)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func relativeLuminance(of linearRGB: SIMD3<Double>) -> Double {
    simd_dot(linearRGB, sRGBLuminanceWeights)
}

func prefersBlackForeground(over luminance: Double) -> Bool {
    let backdrop = luminance + contrastLuminanceOffset
    return backdrop / contrastLuminanceOffset >= (1 + contrastLuminanceOffset) / backdrop
}

extension Color.Resolved {
    func adjustedContrast(against ground: Self, minimum: Double) -> Self? {
        let ink = linearRGB
        let luminance = relativeLuminance(of: ink)
        let visibleLuminance = min(max(luminance, 0), 1)
        let backgroundLuminance = min(max(relativeLuminance(of: ground.linearRGB), 0), 1)
        let backdrop = backgroundLuminance + contrastLuminanceOffset
        let darkest = backdrop / minimum - contrastLuminanceOffset
        let lightest = minimum * backdrop - contrastLuminanceOffset
        guard visibleLuminance > darkest, visibleLuminance < lightest else { return nil }

        let towardBlack: Double? = darkest >= 0 ? darkest / luminance : nil
        let towardWhite: Double? = lightest <= 1 ? (1 - lightest) / (1 - luminance) : nil
        let (darkens, retainedInk): (Bool, Double) =
            switch (towardBlack, towardWhite) {
                case (.some(let black), .some(let white)): (black >= white, max(black, white))
                case (.some(let black), nil): (true, black)
                case (nil, .some(let white)): (false, white)
                case (nil, nil): (prefersBlackForeground(over: backgroundLuminance), 0)
            }
        let neutral = SIMD3<Double>(repeating: darkens ? 0 : 1)
        let adjusted = ink * retainedInk + neutral * (1 - retainedInk)

        func channel(_ value: Double) -> Float {
            let rounded = Float(value)
            switch (darkens, Double(rounded)) {
                case (true, let stored) where stored > value: return rounded.nextDown
                case (false, let stored) where stored < value: return rounded.nextUp
                default: return rounded
            }
        }

        return Self(colorSpace: .sRGBLinear, red: channel(adjusted.x), green: channel(adjusted.y), blue: channel(adjusted.z))
    }

    func composited(over background: Self) -> Self {
        if opacity >= 1 { return self }
        guard opacity > 0 else { return background }
        let alpha = Double(opacity)
        let backgroundAlpha = Double(background.opacity) * (1 - alpha)
        let compositedAlpha = alpha + backgroundAlpha
        let foregroundWeight = alpha / compositedAlpha
        let channels = linearRGB * foregroundWeight + background.linearRGB * (1 - foregroundWeight)
        return Self(colorSpace: .sRGBLinear, red: Float(channels.x), green: Float(channels.y), blue: Float(channels.z), opacity: Float(compositedAlpha))
    }

    private var linearRGB: SIMD3<Double> {
        SIMD3(Double(linearRed), Double(linearGreen), Double(linearBlue))
    }
}
