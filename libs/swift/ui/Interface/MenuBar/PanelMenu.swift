public import Color
public import CoreFoundation
internal import Foundation
internal import MemberwiseInit
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct MenuMetrics: Equatable, Sendable {
    public var rowInsets: EdgeInsets = .init(top: 2, leading: 10, bottom: 2, trailing: 10)
    public var rowHeight: CGFloat = 22
    public var highlightInset: CGFloat = 6
    public var highlightCorners: CornerRadii.Tier = .control
    public var hover: HoverDwell = .immediate
    public var sectionSpacing: CGFloat = 4
    public var edgeSpacing: CGFloat = 6
    public var flash: Animation? = .linear(duration: 0.08)
}

public struct MenuRowButtonStyle: PrimitiveButtonStyle {
    let highlight: SurfaceStyle.Tier
    let dismissesPanel: Bool

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dismissPanel) private var dismissPanel
    @Environment(\.panelPresentation) private var presentation
    @Environment(\.panelPin) private var pin
    @Environment(MenuTracking.self) private var menu: MenuTracking?

    @State private var own = MenuTracking()
    @State private var row = UUID()
    @State private var flash: UUID?

    @AccessibilityFocusState private var isSpoken: Bool

    public func makeBody(configuration: Configuration) -> some View {
        let tracking = menu ?? own
        let button = Button(role: configuration.role) {
            tracking.choose(row)
        } label: {
            configuration.label
        }.buttonStyle(MenuRowSurface(highlight: flash == nil ? highlight : nil, row: row, tracking: tracking)).preference(key: MenuRowsKey.self, value: isEnabled ? [row] : []).id(row)
            .accessibilityFocused($isSpoken).onChange(of: tracking.reached == row) { _, isReached in isSpoken = isReached }.onChange(
                of: isEnabled && presentation?.wrappedValue != false && tracking.chosen == row
            ) { _, isChosen in isChosen ? run(configuration, in: tracking) : withdraw(from: tracking) }.onChange(of: dismissPanel?.presentationID) { withdraw(from: tracking) }.onDisappear {
                withdraw(from: tracking)
            }
        switch menu {
        case nil: button
        case .some: button.focusable(false)
        }
    }

    private func run(_ configuration: Configuration, in tracking: MenuTracking) {
        let choice = UUID()
        withAnimation(theme.motion.animation(.custom(theme.menu.flash), policy: motionPolicy, fallback: .cut)) {
            flash = choice
        } completion: {
            switch flash {
            case choice? where tracking.chosen == row && presentation?.wrappedValue != false: perform(configuration, in: tracking)
            case choice?: withdraw(from: tracking)
            case .some, nil: ()
            }
        }
    }

    private func perform(_ configuration: Configuration, in tracking: MenuTracking) {
        let dismissal = dismissesPanel && pin?.wrappedValue != true ? dismissPanel : nil
        withdraw(from: tracking)
        switch dismissal {
        case let dismiss?: dismiss { configuration.trigger() }
        case nil: configuration.trigger()
        }
    }

    private func withdraw(from tracking: MenuTracking) {
        flash = nil
        tracking.finish(row)
    }
}

public struct MenuFormStyle: FormStyle {
    let boundary: RovingBoundary

    @Environment(\.theme) private var theme
    @Environment(\.hairlineWidth) private var hairline
    @Environment(\.panelAvailableSize) private var available
    @Environment(\.panelPresentation) private var presentation
    @Environment(\.dismissPanel) private var dismissPanel

    @State private var tracking = MenuTracking()
    @State private var position = ScrollPosition(idType: UUID.self)

    @FocusState private var isFocused: Bool

    public func makeBody(configuration: Configuration) -> some View {
        let (menu, insets) = (theme.menu, theme.menu.rowInsets)
        let outsets = EdgeInsets(top: -insets.top, leading: -insets.leading, bottom: -insets.bottom, trailing: -insets.trailing)
        ScrollView {
            Group(sections: configuration.content.environment(tracking).environment(\.menuRowOutsets, outsets)) { sections in
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(sections) { section in
                        section.id == sections.first?.id
                            ? nil
                            : Rectangle().fill(theme.colors.borderSubtle).frame(height: hairline).padding(insets.replacing([.top: menu.sectionSpacing, .bottom: menu.sectionSpacing]))
                                .accessibilityHidden(true)
                        section.header.isEmpty
                            ? nil
                            : HStack { section.header }.textRole(.body).fontWeight(.semibold).foregroundStyle(.theme(.secondary)).accessibilityElement(children: .combine).accessibilityAddTraits(
                                .isHeader
                            ).modifier(MenuRowFrame(insets: insets))
                        ForEach(section.content) { row in row.modifier(MenuRowFrame(insets: insets.replacing(row.containerValues.rowInsets))) }
                        section.footer.isEmpty ? nil : HStack { section.footer }.textRole(.footnote).foregroundStyle(.theme(.secondary)).modifier(MenuRowFrame(insets: insets))
                    }
                }.scrollTargetLayout().padding(.vertical, menu.edgeSpacing)
            }
        }.scrollPosition($position).scrollBounceBehavior(.basedOnSize).scrollIndicatorsFlash(trigger: presentation?.wrappedValue).fittedScrollHeight(maxHeight: available?.height).onChange(
            of: tracking.reached
        ) { _, row in $position.commit(row.map { ScrollPosition(id: $0) } ?? position) }.background {
            SwiftUI.Color.clear.focusable(interactions: .edit).focused($isFocused).focusEffectDisabled().onRovingMoveCommand(axes: .vertical) { delta in tracking.step(delta, boundary: boundary) }
                .onKeyPress(keys: [.return, .space], phases: .down) { press in press.heldModifiers.isEmpty && tracking.choose(tracking.highlighted) ? .handled : .ignored }.accessibilityHidden(true)
        }.defaultFocus($isFocused, true).onPreferenceChange(MenuRowsKey.self) { rows in tracking.show(rows) }.onChange(of: presentation?.wrappedValue) { tracking.reset() }.onChange(
            of: dismissPanel?.presentationID
        ) { tracking.reset() }
    }
}

@MainActor @Observable final class MenuTracking {
    private var commands: [UUID]?
    var rows: [UUID] { commands ?? [] }
    private(set) var highlighted: UUID?
    private(set) var reached: UUID?
    private(set) var chosen: UUID?

    func show(_ rows: [UUID]) {
        func retained(_ row: UUID?) -> UUID? { row.flatMap { rows.contains($0) ? $0 : nil } }
        commands = rows
        (highlighted, reached, chosen) = (retained(highlighted), retained(reached), retained(chosen))
    }

    func point(at row: UUID, isInside: Bool) {
        (highlighted, reached) =
            switch (highlighted, isInside) {
            case (_, true): (row, nil)
            case (row?, false): (nil, nil)
            case (_, false): (highlighted, reached)
            }
    }

    func step(_ delta: RovingDelta, boundary: RovingBoundary = .clamp) -> Bool {
        reached =
            switch delta {
            case .up: RovingFocus.step(in: rows, current: highlighted, offset: -1, boundary: boundary)
            case .down: RovingFocus.step(in: rows, current: highlighted, offset: 1, boundary: boundary)
            case .home, .pageUp: rows.first
            case .end, .pageDown: rows.last
            case .left, .right: nil
            }
        highlighted = reached ?? highlighted
        return reached != nil
    }

    @discardableResult func choose(_ row: UUID?) -> Bool {
        let eligible = row.flatMap { row in commands?.contains(row) == false ? nil : row }
        chosen = chosen ?? eligible
        return eligible != nil
    }

    func finish(_ row: UUID? = nil) { chosen = row == nil || chosen == row ? nil : chosen }
    func reset() { (highlighted, reached, chosen) = (nil, nil, nil) }
}

private struct MenuRowsKey: PreferenceKey {
    static let defaultValue: [UUID] = []

    static func reduce(value: inout [UUID], nextValue: () -> [UUID]) { value += nextValue() }
}

private struct MenuRowSurface: ButtonStyle {
    let highlight: SurfaceStyle.Tier?
    let row: UUID
    let tracking: MenuTracking

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.menuRowOutsets) private var outsets

    func makeBody(configuration: Configuration) -> some View {
        let menu = theme.menu
        let isLit = configuration.isPressed || (tracking.chosen ?? tracking.highlighted) == row
        let ink: SolvedColorScheme.Role = isEnabled ? configuration.role == .destructive ? .destructive : .primary : .disabled
        configuration.label.foregroundStyle(.theme(ink)).padding(menu.rowInsets).padding(.horizontal, -menu.highlightInset).frame(maxWidth: .infinity, minHeight: menu.rowHeight, alignment: .leading)
            .surface(isLit ? highlight : nil, in: theme.surfaceShape(menu.highlightCorners)).padding(.horizontal, menu.highlightInset).contentShape(.rect).onHoverIntent(
                dwell: { menu.hover }, isEnabled: isEnabled
            ) { isInside in tracking.point(at: row, isInside: isInside) }.padding(outsets)
    }
}

private struct MenuRowFrame: ViewModifier {
    let insets: EdgeInsets

    @Environment(\.configuredTheme.menu.rowHeight) private var height

    func body(content: Content) -> some View { content.padding(insets).frame(maxWidth: .infinity, minHeight: height, alignment: .leading).geometryGroup() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry fileprivate var menuRowOutsets = EdgeInsets() }

extension FormStyle where Self == MenuFormStyle {
    public static var menu: Self { menu() }

    public static func menu(boundary: RovingBoundary = .clamp) -> Self { Self(boundary: boundary) }
}

extension PrimitiveButtonStyle where Self == MenuRowButtonStyle {
    public static func menuRow(highlight: SurfaceStyle.Tier = .wash(.hover), dismissesPanel: Bool = true) -> Self { Self(highlight: highlight, dismissesPanel: dismissesPanel) }
}
