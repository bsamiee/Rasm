internal import Foundation
internal import Observation
package import SwiftUI

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable package final class WindowScope {
    fileprivate struct Values: Equatable {
        let theme: Theme
        let accent: AdaptiveColor?
        let motion: MotionPolicy
        let scroll: ScrollViewportStyle
        let cursor: CursorStyle?
        let fieldChrome: FieldChrome
        let syntax: SyntaxTheme
        let locale: Locale
        let layoutDirection: LayoutDirection
    }

    fileprivate var values: Values?

    var panelTheme: Theme? {
        values.map { scope in
            var theme = scope.theme
            theme.colors.scopedAccent = scope.accent
            return theme
        }
    }
    var layoutDirection: LayoutDirection? { values?.layoutDirection }
    package var requestedPanelMotion: MotionPolicy { values?.motion ?? .system }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension View {
    func captureWindowScope(_ scope: WindowScope) -> some View { modifier(WindowScopeCapture(scope: scope)) }

    package func inheritedWindowScope(_ scope: WindowScope?) -> some View { modifier(InheritedWindowScope(scope: scope)) }
}

private struct WindowScopeCapture: ViewModifier {
    @Environment(\.configuredTheme) private var theme
    @Environment(\.themeAccent) private var accent
    @Environment(\.requestedMotionPolicy) private var motion
    @Environment(\.scrollViewportStyle) private var scroll
    @Environment(\.cursorStyle) private var cursor
    @Environment(\.fieldChrome) private var fieldChrome
    @Environment(\.syntaxTheme) private var syntax
    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var layoutDirection

    let scope: WindowScope

    func body(content: Content) -> some View {
        let values = WindowScope.Values(
            theme: theme, accent: accent, motion: motion, scroll: scroll, cursor: cursor, fieldChrome: fieldChrome, syntax: syntax, locale: locale, layoutDirection: layoutDirection)
        return content.environment(scope).onChange(of: values, initial: true) { _, next in scope.values = next }
    }
}

private struct InheritedWindowScope: ViewModifier {
    let scope: WindowScope?

    @ContentBuilder func body(content: Content) -> some View {
        switch scope?.values {
        case let values?:
            content.environment(scope).environment(\.theme, values.theme).environment(\.themeAccent, values.accent).environment(\.requestedMotionPolicy, values.motion).environment(
                \.scrollViewportStyle, values.scroll
            ).environment(\.cursorStyle, values.cursor).environment(\.fieldChrome, values.fieldChrome).environment(\.syntaxTheme, values.syntax).environment(\.locale, values.locale).environment(
                \.layoutDirection, values.layoutDirection
            ).observingSystemColors()
        case nil: content
        }
    }
}
