internal import Color
internal import MemberwiseInit
public import SwiftUI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ShortcutHintPolicy: Equatable, Sendable {
    public var modifiers: EventModifiers = .command
    public var delay: Duration = .milliseconds(400)
}

enum ShortcutHintPhase: Equatable, Sendable {
    case idle
    case waiting
    case shown
    case spent

    func next(holding held: EventModifiers, isUsed: Bool, under policy: ShortcutHintPolicy) -> Self {
        switch (held.isDisjoint(with: policy.modifiers), isUsed, self) {
        case (true, _, _): .idle
        case (false, true, _): .spent
        case (false, false, .idle): .waiting
        case (false, false, .waiting), (false, false, .shown), (false, false, .spent): self
        }
    }
}

public struct ShortcutBadge: View {
    @Environment(\.theme) private var theme
    private let shortcut: CommandShortcut

    public init(_ shortcut: CommandShortcut) { self.shortcut = shortcut }

    public var body: some View {
        Text(ShortcutDisplayFormatter.format(shortcut)).font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors.secondary).padding(.horizontal, theme.spacing.xs).padding(
            .vertical, theme.spacing.xxs
        ).background(theme.colors[.disabledSurface], in: theme.surfaceShape(.control))
    }
}

private struct ShortcutHint: ViewModifier {
    let id: Command.ID
    let alignment: Alignment
    @Environment(\.commandCenter) private var center
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        let shortcut = center?.hint(for: id)
        content.overlay(alignment: alignment) {
            shortcut.map { shortcut in ShortcutBadge(shortcut).surface(.panel, in: theme.surfaceShape(.control)).fixedSize().allowsHitTesting(false).accessibilityHidden(true).transition(.opacity) }
        }.animation(theme.motion.animation(.snappy, policy: motionPolicy), value: shortcut)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var shortcutHints = ShortcutHintPolicy() }

extension View { public func shortcutHint(_ id: Command.ID, alignment: Alignment = .center) -> some View { modifier(ShortcutHint(id: id, alignment: alignment)) } }
