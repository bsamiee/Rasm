private import AppKit
internal import Color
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
        appearance.traits.map { scheme, contrast in
            let environment = AdaptiveColor.environment(for: scheme, contrast: contrast)
            return Dictionary(
                uniqueKeysWithValues: Palette.Role.allCases.compactMap { role in role.system.map { color in (role, PerceptualColor(resolved: Color(nsColor: color).resolveHDR(in: environment))) } })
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
