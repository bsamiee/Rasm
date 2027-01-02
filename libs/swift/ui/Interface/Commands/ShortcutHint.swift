public import Color
public import CoreGraphics
internal import MemberwiseInit
public import SwiftUI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ShortcutHintPolicy: Equatable, Sendable {
    public var modifiers: EventModifiers = .command
    public var delay: Duration = .milliseconds(400)
}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct KeyCapMetrics: Equatable, Sendable {
    public var text: Typography.Role = .caption
    public var weight: Font.Weight?
    public var padding: CGSize?
    public var minimumSide: CGFloat = 0
    public var spacing: CGFloat?
    public var corners: CornerRadii.Tier = .control
    public var border: CGFloat = 0
    public var bevel: CGFloat = 0
    public var fill: SolvedColorScheme.Role? = .disabledSurface
    public var ink: SolvedColorScheme.Role = .secondary
    public var outline: SolvedColorScheme.Role = .border
}

public struct ShortcutBadge: View {
    private let legends: [String]
    private let isDimmed: Bool

    @Environment(\.theme) private var theme

    public init(_ legends: [String], isDimmed: Bool = false) { (self.legends, self.isDimmed) = (legends, isDimmed) }
    public init(_ shortcut: CommandShortcut, isDimmed: Bool = false) { self.init(ShortcutDisplayFormatter.display(shortcut).legends, isDimmed: isDimmed) }

    public var body: some View {
        HStack(spacing: theme.keyCap.spacing ?? theme.spacing.xxs) { ForEach(legends.enumerated(), id: \.offset) { _, legend in cap(legend) } }.accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: legends.joined(separator: " ")))
    }

    private func cap(_ legend: String) -> some View {
        let metrics = theme.keyCap
        let shape = theme.surfaceShape(metrics.corners)
        let border = metrics.border.nonnegativeFinite ?? 0
        let edge = border + (metrics.bevel.nonnegativeFinite ?? 0)
        let side = metrics.minimumSide.nonnegativeFinite
        let printed = Text(verbatim: legend).textRole(metrics.text).fontWeight(metrics.weight).monospacedDigit().lineLimit(1).fixedSize().foregroundStyle(.theme(isDimmed ? .muted : metrics.ink))
        let key = printed.padding(.horizontal, metrics.padding?.width ?? theme.spacing.xs).padding(.vertical, metrics.padding?.height ?? theme.spacing.xxs).frame(minWidth: side, minHeight: side)
        return key.background { (isDimmed ? nil : metrics.fill).map { fill in shape.fill(.theme(fill)) } }.overlay {
            edge > 0
                ? ZStack(alignment: .bottom) {
                    shape.stroke(.theme(metrics.outline), lineWidth: border).padding(border / 2)
                    shape.stroke(.theme(metrics.outline), lineWidth: edge).padding(edge / 2).mask(alignment: .bottom) { Rectangle().frame(height: edge) }
                } : nil
        }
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

    isolated deinit { reveal?.cancel() }

    func follow(_ held: EventModifiers, isUsed: Bool, under policy: ShortcutHintPolicy, clock: any Clock<Duration>) {
        let previous = phase
        self.held = held
        phase = previous.next(holding: held, isUsed: isUsed, under: policy)
        modifiers = phase == .shown ? held : []
        switch (previous, phase) {
        case (.waiting, .waiting): ()
        case (_, .waiting):
            reveal = Task { [weak self] in
                try await clock.sleep(for: policy.delay)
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

    func body(content: Content) -> some View {
        let shortcut = center?.hint(for: id)
        content.overlay(alignment: alignment) { shortcut.map { shortcut in ShortcutBadge(shortcut).fixedSize().allowsHitTesting(false).accessibilityHidden(true).transition(.opacity) } }
            .motionAnimation(.snappy, value: shortcut)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var shortcutHints = ShortcutHintPolicy() }

extension View { public func shortcutHint(_ id: Command.ID, alignment: Alignment = .center) -> some View { modifier(ShortcutHint(id: id, alignment: alignment)) } }
