internal import Color
internal import MemberwiseInit
public import SwiftUI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ShortcutHintPolicy: Equatable, Sendable {
    public var modifiers: EventModifiers = .command
    public var delay: Duration = .milliseconds(400)
}

public struct ShortcutBadge: View {
    @Environment(\.theme) private var theme

    private let printed: String

    public init(_ shortcut: CommandShortcut) { self.init(printed: ShortcutDisplayFormatter.format(shortcut)) }
    init(printed: String) { self.printed = printed }

    public var body: some View {
        Text(verbatim: printed).font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors.secondary).padding(.horizontal, theme.spacing.xs).padding(.vertical, theme.spacing.xxs)
            .background(theme.colors[.disabledSurface], in: theme.surfaceShape(.control))
    }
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

@MainActor @Observable final class ShortcutHintReveal {
    private(set) var modifiers: EventModifiers = []

    @ObservationIgnored private var held: EventModifiers = []
    @ObservationIgnored private var phase = ShortcutHintPhase.idle
    @ObservationIgnored private var reveal: Task<Void, any Error>?

    func follow(_ held: EventModifiers, isUsed: Bool, under policy: ShortcutHintPolicy) {
        let previous = phase
        self.held = held
        phase = previous.next(holding: held, isUsed: isUsed, under: policy)
        modifiers = phase == .shown ? held : []
        switch (previous, phase) {
        case (.waiting, .waiting): ()
        case (_, .waiting):
            reveal = Task { [weak self] in
                try await Task.sleep(for: policy.delay)
                try Task.checkCancellation()
                self?.show()
            }
        case (_, .idle), (_, .shown), (_, .spent): reveal.take()?.cancel()
        }
    }

    private func show() { (phase, modifiers) = (.shown, held) }
}

private struct ShortcutHint: ViewModifier {
    let id: Command.ID
    let alignment: Alignment

    @Environment(\.commandCenter) private var center
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        let shortcut = center?.hint(for: id)
        content.overlay(alignment: alignment) {
            shortcut.map { shortcut in ShortcutBadge(shortcut).surface(.panel, in: theme.surfaceShape(.control)).fixedSize().allowsHitTesting(false).accessibilityHidden(true).transition(.opacity) }
        }.motionAnimation(.snappy, value: shortcut)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var shortcutHints = ShortcutHintPolicy() }

extension View { public func shortcutHint(_ id: Command.ID, alignment: Alignment = .center) -> some View { modifier(ShortcutHint(id: id, alignment: alignment)) } }
