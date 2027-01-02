public import Foundation
public import Interface
public import Privacy
public import SwiftUI
internal import Symbols

// --- [TYPES] ---------------------------------------------------------------------------

public struct PermissionControl: View {
    private enum Focus: Hashable {
        case reading
        case action(PermissionAccess.Action)
    }

    private struct Feedback: Equatable {
        let access: PermissionAccess
        let focus: Focus?
    }

    @Environment(\.actionPresentation) private var buttons
    @Environment(\.locale) private var locale
    @Environment(\.motionPolicy) private var motion
    @Environment(\.openURL) private var openURL
    @Environment(\.panelPresentation) private var panel
    @Environment(\.permissionListStyle) private var style
    @Environment(\.renderActivity) private var activity
    @Environment(\.theme) private var theme
    @Environment(\.windowObserver) private var window

    @AccessibilityFocusState private var focus: Focus?
    @State private var inViewport = false
    @State private var bounce = false
    @State private var perceived: PermissionAccess?

    private let permission: Permission
    private let subject: LocalizedStringResource
    private let monitor: PermissionMonitor
    private let animation: Motion.Timing
    private let prerequisite: Permission?

    public init(_ permission: Permission, title: LocalizedStringResource? = nil, monitor: PermissionMonitor, prerequisite: Permission? = nil, animation: Motion.Timing = .micro) {
        self.prerequisite = prerequisite
        (self.permission, subject, self.monitor, self.animation) = (permission, title ?? permission.title, monitor, animation)
    }

    public var body: some View {
        let entry = monitor.entries[permission]
        let access = entry?.access ?? PermissionAccess()
        let isPresented = panel?.wrappedValue != false && window?.isVisible != false && window?.isMiniaturized != true
        let followed: Set<Permission> = isPresented ? Set([permission, prerequisite].compactMap(\.self)) : []
        let isVisible = inViewport && isPresented && window?.isOccluded != true && !activity.isPaused
        let timing = isVisible ? animation : .instant
        let animates = motion.permitsMotion && theme.motion.animation(timing) != nil
        content(entry, access: access, animates: animates).motionAnimation(timing, value: access.reading, fallback: .fade).onGeometryChange(for: Bool.self) { proxy in
            let bounds = CGRect(origin: .zero, size: proxy.size)
            return !bounds.isEmpty && bounds.intersects(proxy.bounds(of: .scrollView) ?? bounds)
        } action: { inside in
            inViewport = inside
        }.task(id: followed) { await monitor.follow(followed) }.onChange(of: window?.isKey == true) { monitor.refresh() }.onChange(
            of: isVisible ? Feedback(access: access, focus: focus) : nil, initial: true
        ) { previous, current in report(current, since: previous, of: entry, animates: animates) }
    }

    // --- [PRESENTATION]

    @ContentBuilder private func content(_ entry: PermissionMonitor.Entry?, access: PermissionAccess, animates: Bool) -> some View {
        let available = prerequisite.map { monitor[$0]?.allowsUse == true } ?? true
        let choices = available ? monitor.actions(for: permission) : []
        switch (entry, choices.first) {
        case (let entry?, .some): HStack(spacing: theme.spacing.sm) { ForEach(choices, id: \.self) { choice in button(for: choice, of: entry, animates: animates) } }
        case (nil, _), (.some, nil):
            let title = Text(access.title)
            indicator(of: access.reading, title: title).symbolEffect(.bounce, options: .nonRepeating, value: bounce).symbolEffectsRemoved(!animates).accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(subject)).accessibilityValue(title).accessibilityFocused($focus, equals: .reading)
        }
    }

    @ContentBuilder private func indicator(of reading: Permission.Status?, title: Text) -> some View {
        let success = reading == .granted
        let symbol = reading.flatMap { style.symbols[$0] }
        let color = success ? style.granted ?? AnyShapeStyle(theme.colors.success) : AnyShapeStyle(theme.colors.secondary)
        Group {
            switch (reading, symbol) {
            case (_, let symbol?): Glyph(symbol, label: title).help(title)
            case (nil, nil): ProgressView().controlSize(.small)
            case (.granted?, nil):
                Label {
                    title
                } icon: {
                    theme.statusSymbols[Notice.Severity.success.role].map { symbol in Glyph(symbol) }
                }
            case (.some, nil): title
            }
        }.foregroundStyle(color)
    }

    private func button(for choice: PermissionAccess.Action, of entry: PermissionMonitor.Entry, animates: Bool) -> some View {
        let command = choice.command(for: permission, in: monitor, style: style, openURL: openURL)
        let text = entry.run.isRunning && (!animates || buttons.indicator == nil) ? command.running : command.idle
        return AsyncActionButton(text, run: entry.run) { (progress: ProgressManager) async in
            await monitor.perform(choice, for: permission, progress: progress, request: command.perform, completion: command.completion)
        }.transformEnvironment(\.actionPresentation) { style in style.indicator = animates ? style.indicator : nil }.accessibilityLabel(
            Text("\(Text(subject)), \(Text(command.idle))", bundle: .module)
        ).accessibilityFocused($focus, equals: .action(choice))
    }

    // --- [FEEDBACK]

    private func report(_ current: Feedback?, since previous: Feedback?, of entry: PermissionMonitor.Entry?, animates: Bool) {
        let prior = previous == nil ? nil : perceived
        let access = current?.access
        let isGranted = access?.reading == .granted
        let losesButton = previous?.focus.map { focus in focus != .reading } == true && access?.actions(for: permission).isEmpty == true
        perceived = access?.reading == .unavailable ? prior : access
        focus = losesButton ? .reading : focus
        let change = access?.announcement(about: subject, since: prior)
        let message = change.flatMap { entry?.claim($0) }
        bounce = bounce != (animates && isGranted && message != nil)
        let isReadByFocus = isGranted && (losesButton || current?.focus == .reading)
        monitor.announce(isReadByFocus ? nil : message, as: isGranted ? .success : .failure, in: locale)
    }
}
