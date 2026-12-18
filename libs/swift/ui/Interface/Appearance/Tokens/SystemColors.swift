package import AppKit
internal import Color
private import CoreGraphics
internal import Foundation
internal import Observation
internal import SwiftUI
private import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

final class SystemColors: Hashable, Sendable {
    private let samples: Mutex<[ThemeDocument.Appearance: [Palette.Role: PerceptualColor]]>

    init(_ samples: [ThemeDocument.Appearance: [Palette.Role: PerceptualColor]] = [:]) { self.samples = Mutex(samples) }

    func colors(for appearance: ThemeDocument.Appearance) -> [Palette.Role: PerceptualColor] {
        samples.withLock { samples in samples[appearance] }
            ?? {
                let sample = Self.sample(appearance)
                samples.withLock { samples in samples[appearance] = sample }
                return sample
            }()
    }

    func refreshed() -> SystemColors {
        let held = samples.withLock(\.self)
        let current = Dictionary(uniqueKeysWithValues: held.keys.map { appearance in (appearance, Self.sample(appearance)) })
        return current == held ? self : SystemColors(current)
    }

    private static func sample(_ appearance: ThemeDocument.Appearance) -> [Palette.Role: PerceptualColor] {
        appearance.traits.flatMap { scheme, contrast in
            NSAppearance.resolved(for: scheme, contrast: contrast).map { effective in
                Dictionary(uniqueKeysWithValues: Palette.Role.allCases.compactMap { role in role.system.flatMap { color in color.resolvedPerceptualColor(in: effective).map { (role, $0) } } })
            }
        } ?? [:]
    }

    static func == (lhs: SystemColors, rhs: SystemColors) -> Bool { lhs === rhs }

    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

final class SystemColorStore: Observable, Sendable {
    static let shared = SystemColorStore()

    private let registrar = ObservationRegistrar()
    private let state = Mutex(SystemColors())
    private let tokens: [NotificationCenter.ObservationToken]

    var colors: SystemColors {
        registrar.access(self, keyPath: \.colors)
        return state.withLock(\.self)
    }

    private init() {
        tokens = [
            NotificationCenter.default.addObserver(of: NSColor.self, for: .systemColorsDidChange) { _ in SystemColorStore.shared.refresh() },
            NotificationCenter.default.addObserver(of: NSApplication.self, for: .didBecomeActive) { _ in SystemColorStore.shared.refresh() }
        ]
    }

    private func refresh() {
        let held = state.withLock(\.self)
        let current = held.refreshed()
        switch current {
        case held: break
        default: registrar.withMutation(of: self, keyPath: \.colors) { state.withLock { state in state = current } }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private enum SystemColorSpace {
    case linear(NSColorSpace)
    case encoded(NSColorSpace)

    static let preferred: Self = CGColorSpace(name: CGColorSpace.extendedLinearSRGB).flatMap(NSColorSpace.init(cgColorSpace:)).map(Self.linear) ?? .encoded(.extendedSRGB)
}

extension NSAppearance {
    package static func resolved(for colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> NSAppearance? {
        let name: NSAppearance.Name =
            switch (colorScheme, contrast) {
            case (.dark, .increased): .accessibilityHighContrastDarkAqua
            case (.dark, _): .darkAqua
            case (.light, .increased): .accessibilityHighContrastAqua
            case (.light, _): .aqua
            @unknown default: .aqua
            }
        return NSAppearance(named: name)
    }
}

extension NSColor {
    package func resolvedPerceptualColor(in appearance: NSAppearance) -> PerceptualColor? {
        var resolved: PerceptualColor?
        appearance.performAsCurrentDrawingAppearance {
            resolved =
                switch SystemColorSpace.preferred {
                case .linear(let space):
                    usingColorSpace(space).map { converted in
                        PerceptualColor(
                            gamut: .sRGB, linear: SIMD3(Double(converted.redComponent), Double(converted.greenComponent), Double(converted.blueComponent)),
                            alpha: Double(converted.alphaComponent))
                    }
                case .encoded(let space):
                    usingColorSpace(space).map { converted in
                        PerceptualColor(
                            gamut: .sRGB, encoded: SIMD3(Double(converted.redComponent), Double(converted.greenComponent), Double(converted.blueComponent)),
                            alpha: Double(converted.alphaComponent))
                    }
                }
        }
        return resolved
    }
}

extension Palette.Role {
    fileprivate var system: NSColor? {
        switch self {
        case .canvas: .textBackgroundColor
        case .surface: .controlBackgroundColor
        case .panel, .raisedSurface: .windowBackgroundColor
        case .overlay: .underPageBackgroundColor
        case .primary: .labelColor
        case .secondary: .secondaryLabelColor
        case .muted: .tertiaryLabelColor
        case .disabled: .disabledControlTextColor
        case .border, .borderSubtle: .separatorColor
        case .accent: .controlAccentColor
        case .success: .systemGreen
        case .warning: .systemOrange
        case .destructive: .systemRed
        case .info: .systemTeal
        case .selection, .scrim, .shadow: nil
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension EnvironmentValues { @Entry var systemColors: SystemColors? }

private struct SystemColorHost: ViewModifier { func body(content: Content) -> some View { content.environment(\.systemColors, SystemColorStore.shared.colors) } }

extension View { func observingSystemColors() -> some View { modifier(SystemColorHost()) } }
