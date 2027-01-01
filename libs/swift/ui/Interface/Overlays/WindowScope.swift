internal import Foundation
internal import Observation
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct PanelValues: Equatable {
    let theme: Theme
    let accent: AdaptiveColor?
    let appearance: ResolvedAppearance
    let motion: Motion.Policy
    let reduceMotion: Bool
    let crossFade: Bool
    let fields: FieldChrome
    let icons: FileIconRules
    let locale: Locale
    let direction: LayoutDirection
    let typeSize: DynamicTypeSize
    let weight: LegibilityWeight?
    let controls: ControlSize
}

extension EnvironmentValues {
    fileprivate var panelValues: PanelValues {
        get {
            PanelValues(
                theme: configuredTheme, accent: themeAccent, appearance: resolvedAppearance, motion: motionPolicy, reduceMotion: accessibilityReduceMotion,
                crossFade: accessibilityPrefersCrossFadeTransitions, fields: fieldChrome, icons: fileIconRules, locale: locale, direction: layoutDirection, typeSize: dynamicTypeSize,
                weight: legibilityWeight, controls: controlSize)
        }
        set {
            newValue.appearance.apply(to: &self)
            (configuredTheme, themeAccent, motionLimit, fieldChrome, fileIconRules) = (newValue.theme, newValue.accent, newValue.motion, newValue.fields, newValue.icons)
            (_accessibilityReduceMotion, accessibilityPrefersCrossFadeTransitions) = (newValue.reduceMotion, newValue.crossFade)
            (locale, layoutDirection, dynamicTypeSize, legibilityWeight, controlSize) = (newValue.locale, newValue.direction, newValue.typeSize, newValue.weight, newValue.controls)
        }
    }
}

@MainActor @Observable package final class WindowScope {
    private struct Contribution {
        let value: Any
        let write: @MainActor (inout EnvironmentValues) -> Void
    }

    private var contributions: OrderedDictionary<PartialKeyPath<EnvironmentValues>, OrderedDictionary<UUID, Contribution>> = [:]
    private var panel: PanelValues? { captured(\.panelValues) }

    var theme: Theme { captured(\.theme) ?? captured(\.configuredTheme) ?? panel?.theme ?? .system }
    var locale: Locale { captured(\.locale) ?? panel?.locale ?? .current }
    var layoutDirection: LayoutDirection { captured(\.layoutDirection) ?? panel?.direction ?? .leftToRight }
    package var motionPolicy: Motion.Policy { max(captured(\.motionLimit) ?? .system, panel?.motion ?? .system) }

    func animation(_ custom: Animation?) -> Animation? { theme.motion.animation(custom.map(Motion.Timing.custom) ?? .snappy, policy: motionPolicy) }

    fileprivate func capture<Value>(_ value: Value, at key: WritableKeyPath<EnvironmentValues, Value>, by owner: UUID) {
        contributions[key, default: [:]][owner] = Contribution(value: value) { $0[keyPath: key] = value }
    }

    fileprivate func release(_ key: PartialKeyPath<EnvironmentValues>, by owner: UUID) {
        contributions[key]?.removeValue(forKey: owner)
        contributions[key] = contributions[key].flatMap { $0.isEmpty ? nil : $0 }
    }

    fileprivate func apply(to environment: inout EnvironmentValues) {
        contributions[\.panelValues]?.values.last?.write(&environment)
        contributions.elements.forEach { key, values in (key == \.panelValues ? nil : values.values.last)?.write(&environment) }
    }

    private func captured<Value>(_ key: KeyPath<EnvironmentValues, Value>) -> Value? { contributions[key]?.values.last?.value as? Value }
}

private struct PanelInheritance<Value: Equatable>: ViewModifier {
    private struct Capture: Equatable {
        let value: Value
        let key: WritableKeyPath<EnvironmentValues, Value>
        let scope: WindowScope?

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.value == rhs.value && lhs.key == rhs.key && lhs.scope === rhs.scope }
    }

    let key: WritableKeyPath<EnvironmentValues, Value>

    @Environment private var value: Value
    @Environment(WindowScope.self) private var scope: WindowScope?

    @State private var owner = UUID()

    init(_ key: WritableKeyPath<EnvironmentValues, Value>) {
        self.key = key
        _value = Environment(key)
    }

    func body(content: Content) -> some View {
        let capture = Capture(value: value, key: key, scope: scope)
        content.onChange(of: capture, initial: true) { previous, next in
            (previous.scope === next.scope && previous.key == next.key ? nil : previous.scope)?.release(previous.key, by: owner)
            next.scope?.capture(next.value, at: next.key, by: owner)
        }.onDisappear { scope?.release(key, by: owner) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func inheritedByPanels(_ key: WritableKeyPath<EnvironmentValues, some Equatable>) -> some View { modifier(PanelInheritance(key)) }

    package func inheritedWindowScope(_ scope: WindowScope?) -> some View { transformEnvironment(\.self) { environment in scope?.apply(to: &environment) }.environment(scope).observingSystemColors() }

    func captureWindowScope(_ scope: WindowScope) -> some View { inheritedByPanels(\.panelValues).environment(scope) }
}
