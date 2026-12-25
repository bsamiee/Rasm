internal import AppKit
internal import Color
internal import Foundation
internal import Observation
internal import SwiftUI
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@objc private protocol AccessibilityAppearances {
    @objc(_aquaAppearanceWithAccessibility:) optional func aqua(accessibility: Bool) -> NSAppearance?
    @objc(_darkAquaAppearanceWithAccessibility:) optional func darkAqua(accessibility: Bool) -> NSAppearance?
}

final class SystemColors: Hashable, Sendable {
    private let samples: Mutex<[ThemeDocument.Appearance: [SolvedColorScheme.Role: PerceptualColor]]>
    let choosesAccent = UserDefaults.standard.object(forKey: "AppleAccentColor") != nil

    init(_ samples: [ThemeDocument.Appearance: [SolvedColorScheme.Role: PerceptualColor]] = [:]) { self.samples = Mutex(samples) }

    func colors(for appearance: ThemeDocument.Appearance) -> [SolvedColorScheme.Role: PerceptualColor] {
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
        let next = SystemColors(current)
        return current == held && next.choosesAccent == choosesAccent ? self : next
    }

    private static func sample(_ appearance: ThemeDocument.Appearance) -> [SolvedColorScheme.Role: PerceptualColor] {
        appearance.traits.flatMap { scheme, contrast in
            NSAppearance.resolved(for: scheme, contrast: contrast).map { effective in
                Dictionary(
                    uniqueKeysWithValues: SolvedColorScheme.Role.allCases.compactMap { role in role.system.flatMap { color in color.resolvedPerceptualColor(in: effective).map { (role, $0) } } })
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

    private init() {
        tokens = [
            NotificationCenter.default.addObserver(of: NSColor.self, for: .systemColorsDidChange) { _ in SystemColorStore.shared.refresh() },
            NotificationCenter.default.addObserver(of: NSApplication.self, for: .didBecomeActive) { _ in SystemColorStore.shared.refresh() }
        ]
    }

    var colors: SystemColors {
        registrar.access(self, keyPath: \.colors)
        return state.withLock(\.self)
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

private struct SystemColorHost: ViewModifier { func body(content: Content) -> some View { content.environment(\.systemColors, SystemColorStore.shared.colors) } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSAppearance {
    static func resolved(for colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> NSAppearance? {
        let appearances = NSAppearance.self as AnyObject
        return switch (colorScheme, contrast) {
        case (.dark, .increased): appearances.darkAqua?(accessibility: true) ?? NSAppearance(named: .accessibilityHighContrastDarkAqua)
        case (.dark, _): NSAppearance(named: .darkAqua)
        case (.light, .increased): appearances.aqua?(accessibility: true) ?? NSAppearance(named: .accessibilityHighContrastAqua)
        case (.light, _): NSAppearance(named: .aqua)
        @unknown default: NSAppearance(named: .aqua)
        }
    }
}

extension NSColor {
    func resolvedPerceptualColor(in appearance: NSAppearance) -> PerceptualColor? {
        var resolved: PerceptualColor?
        appearance.performAsCurrentDrawingAppearance { resolved = PerceptualColor(cgColor: cgColor) }
        return resolved
    }
}

extension SolvedColorScheme.Role {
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
        case .hover: .quaternarySystemFill
        case .pressed: .tertiarySystemFill
        case .disabledSurface: .quinarySystemFill
        case .borderFocused: .keyboardFocusIndicatorColor
        case .success: .systemGreen
        case .warning: .systemOrange
        case .destructive: .systemRed
        case .info: .systemTeal
        default: nil
        }
    }
}

extension EnvironmentValues { @Entry var systemColors: SystemColors? }

extension View { func observingSystemColors() -> some View { modifier(SystemColorHost()) } }
