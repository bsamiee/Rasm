internal import Foundation
internal import Observation
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable package final class WindowScope {
    private struct Contribution {
        let value: Any
        let write: @MainActor (inout EnvironmentValues) -> Void
    }

    private var contributions: [PartialKeyPath<EnvironmentValues>: OrderedDictionary<UUID, Contribution>] = [:]

    private func captured<Value>(_ key: KeyPath<EnvironmentValues, Value>) -> Value? { contributions[key]?.values.last?.value as? Value }

    var theme: Theme { captured(\.configuredTheme) ?? .system }
    var locale: Locale { captured(\.locale) ?? .current }
    var layoutDirection: LayoutDirection { captured(\.layoutDirection) ?? .leftToRight }
    package var motionPolicy: Motion.Policy { captured(\.motionLimit) ?? .system }

    func animation(_ custom: Animation?) -> Animation? { theme.motion.animation(custom.map(Motion.Timing.custom) ?? .snappy, policy: motionPolicy) }

    fileprivate func capture<Value>(_ value: Value, at key: WritableKeyPath<EnvironmentValues, Value>, by owner: UUID) {
        contributions[key, default: [:]][owner] = Contribution(value: value) { $0[keyPath: key] = value }
    }

    fileprivate func release(_ key: PartialKeyPath<EnvironmentValues>, by owner: UUID) { contributions[key]?.removeValue(forKey: owner) }

    fileprivate func apply(to environment: inout EnvironmentValues) { contributions.values.compactMap(\.values.last).forEach { contribution in contribution.write(&environment) } }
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
        content.onAppear { scope?.capture(value, at: key, by: owner) }.onChange(of: capture) { previous, next in
            previous.scope?.release(previous.key, by: owner)
            next.scope?.capture(next.value, at: next.key, by: owner)
        }.onDisappear { scope?.release(key, by: owner) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func inheritedByPanels(_ key: WritableKeyPath<EnvironmentValues, some Equatable>) -> some View { modifier(PanelInheritance(key)) }

    func captureWindowScope(_ scope: WindowScope) -> some View {
        inheritedByPanels(\.configuredTheme).inheritedByPanels(\.themeAccent).inheritedByPanels(\._colorSchemeContrast).inheritedByPanels(\.motionLimit).inheritedByPanels(\.fieldChrome)
            .inheritedByPanels(\.locale).inheritedByPanels(\.layoutDirection).inheritedByPanels(\.dynamicTypeSize).inheritedByPanels(\.legibilityWeight).inheritedByPanels(\.controlSize).environment(
                scope)
    }

    package func inheritedWindowScope(_ scope: WindowScope?) -> some View { transformEnvironment(\.self) { environment in scope?.apply(to: &environment) }.environment(scope).observingSystemColors() }
}
