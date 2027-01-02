internal import AppKit
internal import Color
internal import ColorUI
internal import Desktop
internal import Foundation
internal import Observation
internal import SwiftUI
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class SystemColors: Hashable, Sendable {
    struct Sample: Sendable {
        let colors: [SolvedColorScheme.Role: PerceptualColor]
        let isReusable: Bool
    }

    private let supplied: [ThemeDocument.Appearance: [SolvedColorScheme.Role: PerceptualColor]]
    private let native: @Sendable (NSColor, NSAppearance) -> PerceptualColor?
    private let samples: Mutex<[ThemeDocument.Appearance: [SolvedColorScheme.Role: PerceptualColor]]>
    let choosesAccent = NSColor.hasExplicitControlAccent

    init(
        _ supplied: [ThemeDocument.Appearance: [SolvedColorScheme.Role: PerceptualColor]] = [:],
        reading native: @escaping @Sendable (NSColor, NSAppearance) -> PerceptualColor? = { color, appearance in color.resolvedPerceptualColor(in: appearance) }
    ) {
        (self.supplied, self.native) = (supplied, native)
        samples = Mutex([:])
    }

    func sample(in environment: EnvironmentValues) -> Sample {
        let (scheme, contrast) = (environment.colorScheme, environment.colorSchemeContrast)
        let key = ThemeDocument.Appearance(scheme: scheme, contrast: contrast)
        let appearance = NSAppearance.resolved(for: scheme, contrast: contrast)
        let isCanonical = appearance?.isCanonical(for: scheme, contrast: contrast) == true
        return supplied[key].map { colors in Sample(colors: colors, isReusable: isCanonical && SolvedColorScheme.Role.system.allSatisfy { _, roles in roles.allSatisfy { colors[$0] != nil } }) }
            ?? (isCanonical ? samples.withLock { $0[key] } : nil).map { Sample(colors: $0, isReusable: true) } ?? read(key, from: appearance, isCanonical: isCanonical, in: environment)
    }

    func refreshed() -> SystemColors {
        let held = samples.withLock(\.self)
        let next = SystemColors(supplied, reading: native)
        let unchanged = held.allSatisfy { key, colors in
            key.descriptor.traits.map { scheme, contrast in
                let sample = next.sample(in: ResolvedAppearance(colorScheme: scheme, contrast: contrast).environmentValues)
                return sample.isReusable && sample.colors == colors
            } == true
        }
        return unchanged && next.choosesAccent == choosesAccent ? self : next
    }

    static func == (lhs: SystemColors, rhs: SystemColors) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    private func read(_ key: ThemeDocument.Appearance, from appearance: NSAppearance?, isCanonical: Bool, in environment: EnvironmentValues) -> Sample {
        let readings = SolvedColorScheme.Role.system.map { color, roles in
            let read = appearance.flatMap { appearance in native(color, appearance) }
            let sample = read ?? PerceptualColor(resolved: SwiftUI.Color(nsColor: color).resolveHDR(in: environment))
            return (colors: roles.map { role in (role, sample) }, matched: read != nil)
        }
        let colors = Dictionary(uniqueKeysWithValues: readings.flatMap(\.colors))
        let isReusable = isCanonical && readings.allSatisfy(\.matched)
        let kept =
            isReusable
            ? samples.withLock { held in
                held.merge([key: colors]) { first, _ in first }
                return held[key]
            } : nil
        return Sample(colors: kept ?? colors, isReusable: isReusable)
    }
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

    @MainActor private func refresh() {
        let held = state.withLock(\.self)
        switch held.refreshed() {
        case held: ()
        case let current: registrar.withMutation(of: self, keyPath: \.colors) { state.withLock { latest in latest = latest === held ? current : latest } }
        }
    }
}

private struct SystemColorHost: ViewModifier { func body(content: Content) -> some View { content.environment(\.systemColors, SystemColorStore.shared.colors) } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry var systemColors: SystemColors? }

extension View { func observingSystemColors() -> some View { modifier(SystemColorHost()) } }

extension SolvedColorScheme.Role {
    fileprivate static var system: [(NSColor, [Self])] {
        [
            (.textBackgroundColor, [.canvas]), (.controlBackgroundColor, [.surface]), (.windowBackgroundColor, [.panel, .raisedSurface]), (.underPageBackgroundColor, [.overlay]),
            (.labelColor, [.primary]), (.secondaryLabelColor, [.secondary]), (.tertiaryLabelColor, [.muted]), (.disabledControlTextColor, [.disabled]), (.separatorColor, [.border, .borderSubtle]),
            (.controlAccentColor, [.accent]), (.quaternarySystemFill, [.hover]), (.tertiarySystemFill, [.pressed]), (.quinarySystemFill, [.disabledSurface]),
            (.keyboardFocusIndicatorColor, [.borderFocused]), (.systemGreen, [.success]), (.systemOrange, [.warning]), (.systemRed, [.destructive]), (.systemTeal, [.info])
        ]
    }
}
