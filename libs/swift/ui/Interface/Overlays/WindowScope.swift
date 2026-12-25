internal import AppKit
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable package final class WindowScope {
    private var values: [PartialKeyPath<EnvironmentValues>: @MainActor (inout EnvironmentValues) -> Void] = [:]

    var environment: EnvironmentValues { values.values.reduce(into: EnvironmentValues()) { environment, apply in apply(&environment) } }

    package var motionPolicy: Motion.Policy { max(environment.requestedMotionPolicy, NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .reduced : .system) }

    func animation(_ custom: Animation?) -> Animation? { environment.configuredTheme.motion.animation(custom.map(Motion.Timing.custom) ?? .snappy, policy: motionPolicy) }

    fileprivate func capture<Value>(_ value: Value, at key: WritableKeyPath<EnvironmentValues, Value>) { values[key] = { $0[keyPath: key] = value } }

    fileprivate func apply(to environment: inout EnvironmentValues) { values.values.forEach { $0(&environment) } }
}

private struct PanelInheritance<Value: Equatable>: ViewModifier {
    let key: WritableKeyPath<EnvironmentValues, Value>

    @Environment private var value: Value
    @Environment(WindowScope.self) private var scope: WindowScope?

    init(_ key: WritableKeyPath<EnvironmentValues, Value>) {
        self.key = key
        _value = Environment(key)
    }

    func body(content: Content) -> some View { content.onChange(of: value, initial: true) { _, next in scope?.capture(next, at: key) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func inheritedByPanels(_ key: WritableKeyPath<EnvironmentValues, some Equatable>) -> some View { modifier(PanelInheritance(key)) }

    func captureWindowScope(_ scope: WindowScope) -> some View {
        inheritedByPanels(\.configuredTheme).inheritedByPanels(\.themeAccent).inheritedByPanels(\.colorSchemeContrastOverride).inheritedByPanels(\.requestedMotionPolicy).inheritedByPanels(
            \.fieldChrome
        ).inheritedByPanels(\.syntaxTheme).inheritedByPanels(\.locale).inheritedByPanels(\.layoutDirection).inheritedByPanels(\.dynamicTypeSize).inheritedByPanels(\.legibilityWeight)
            .inheritedByPanels(\.controlSize).inheritedByPanels(\.noticeMetrics).environment(scope)
    }

    package func inheritedWindowScope(_ scope: WindowScope?) -> some View { transformEnvironment(\.self) { environment in scope?.apply(to: &environment) }.environment(scope).observingSystemColors() }
}
