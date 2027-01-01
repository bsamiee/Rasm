internal import Accessibility
public import Foundation
public import Interface
public import Privacy
public import SwiftUI
internal import Symbols

// --- [TYPES] ---------------------------------------------------------------------------

struct PermissionPresentation {
    let panel: Binding<Bool>?
    let window: WindowObserver?

    @MainActor var presented: Bool { panel?.wrappedValue != false && window?.isVisible != false && window?.isMiniaturized != true }
    @MainActor var exposed: Bool { presented && window?.isOccluded != true }
    @MainActor var isKey: Bool { window?.isKey == true }
}

struct PermissionLabel {
    let item: PermissionList.Item
    let grantedSymbol: SymbolSource?
    let updates: LocalizedStringResource?
    let reporting: Bool
    let announce: (@MainActor (String) -> Void)?
    let isCurrent: @MainActor () -> Bool
    let claimAnnouncement: @MainActor () -> Bool
}

public struct PermissionControl<Indicator: View, Failure: Error>: View {
    private enum Focus: Hashable {
        case subject
        case action
    }

    private struct Feedback: Equatable {
        let access: PermissionAccess
        let focus: Focus?
        let run: ObjectIdentifier?
        let failures: Int
    }

    @MainActor private final class Submission {
        struct Offer {
            let choice: PermissionAccess.Action
            weak var run: ActionRun?
            let presentation: PermissionPresentation
            let perform: @MainActor (PermissionAccess.Action, ProgressManager) async throws(Failure) -> Void
        }

        lazy var local = ActionRun()
        var offer: Offer?
        var mounted = false
        var lastReadable: PermissionAccess?
        private weak var progress: ProgressManager?
        private var submitted: PermissionAccess.Action?

        func owns(_ run: ActionRun?) -> Bool { progress != nil && progress === run?.progress }

        var runningChoice: PermissionAccess.Action? { owns(offer?.run) && offer?.run?.isRunning == true ? submitted : nil }

        func submit(_ choice: PermissionAccess.Action) -> @MainActor (ProgressManager) async throws(Failure) -> Void {
            { [weak self] progress async throws(Failure) in
                switch self?.offer {
                case let offer? where self?.mounted == true && offer.presentation.presented && offer.choice == choice && offer.run?.progress === progress && !Task.isCancelled:
                    self?.submitted = choice
                    self?.progress = progress
                    try await offer.perform(choice, progress)
                default: ()
                }
            }
        }
    }

    @Environment(\.actionPresentation) private var buttons
    @Environment(\.locale) private var locale
    @Environment(\.motionPolicy) private var motion
    @Environment(\.permissionPresentation) private var presentation
    @Environment(\.prefersStackedText) private var prefersStackedText
    @Environment(\.renderActivity) private var activity
    @Environment(\.theme) private var theme

    @AccessibilityFocusState private var focus: Focus?
    @State private var submission = Submission()
    @State private var inViewport = false
    @State private var bounce = false

    private let subject: LocalizedStringResource
    private let access: PermissionAccess
    private let choice: PermissionAccess.Action?
    private let given: ActionRun?
    private let animation: Motion.Timing
    private let settingsTitle: LocalizedStringResource?
    private let label: PermissionLabel?
    private let onFailure: (@MainActor (Failure) -> Void)?
    private let action: @MainActor (PermissionAccess.Action, ProgressManager) async throws(Failure) -> Void
    private let indicator: @MainActor (Permission.Status?, Text) -> Indicator

    public init(
        _ subject: LocalizedStringResource, status: Permission.Status?, isRequestable: Bool = true, run: ActionRun? = nil, animation: Motion.Timing = .micro,
        settingsTitle: LocalizedStringResource? = nil, onFailure: (@MainActor (Failure) -> Void)? = nil, action: @escaping @MainActor (PermissionAccess.Action) async throws(Failure) -> Void,
        @ContentBuilder indicator: @escaping @MainActor (Permission.Status?, Text) -> Indicator = { _, title in title }
    ) {
        self.subject = subject
        access = PermissionAccess(status)
        choice = access.action(isRequestable: isRequestable)
        given = run
        self.animation = animation
        self.settingsTitle = settingsTitle
        label = nil
        self.onFailure = onFailure
        self.action = { choice, _ async throws(Failure) in try await action(choice) }
        self.indicator = indicator
    }

    init(label: PermissionLabel, access: PermissionAccess, run: ActionRun?, animation: Motion.Timing, action: @escaping @MainActor (PermissionAccess.Action, ProgressManager) async -> Void)
    where Indicator == Text, Failure == Never {
        subject = label.item.title ?? label.item.permission.title
        self.access = access
        choice = access.action(for: label.item.permission)
        given = run
        self.animation = animation
        settingsTitle = nil
        self.label = label
        onFailure = nil
        self.action = action
        indicator = { _, title in title }
    }

    public var body: some View {
        let visible = inViewport && presentation.exposed && !activity.isPaused && label?.reporting != false
        let timing = visible ? animation : .instant
        let animates = motion.permitsMotion && theme.motion.animation(timing) != nil
        let run = given ?? (choice == nil ? nil : submission.local)
        let feedback = visible ? Feedback(access: access, focus: focus, run: given.map(ObjectIdentifier.init), failures: run?.failures ?? 0) : nil
        submission.offer = choice.map { Submission.Offer(choice: $0, run: run, presentation: presentation, perform: action) }
        let controls = controls(run: run, animates: animates)

        return Group {
            if let label {
                LabeledContent {
                    controls
                } label: {
                    description(label)
                }.accessibilityElement(children: .contain)
            } else {
                controls
            }
        }.motionAnimation(timing, value: access.reading, fallback: .fade).onGeometryChange(for: Bool.self) { proxy in
            let bounds = CGRect(origin: .zero, size: proxy.size)
            return !bounds.isEmpty && bounds.intersects(proxy.bounds(of: .scrollView) ?? bounds)
        } action: { inside in
            inViewport = inside
        }.onAppear { submission.mounted = true }.onDisappear {
            submission.mounted = false
            submission.lastReadable = nil
        }.onChange(of: feedback, initial: true) { previous, current in report(current, since: previous, run: run, animates: animates) }
    }

    // --- [PRESENTATION]

    @ContentBuilder private func description(_ label: PermissionLabel) -> some View {
        let entry = Label {
            VStack(alignment: .leading, spacing: theme.spacing.xs) {
                Text(subject).foregroundStyle(theme.colors.primary)
                label.item.reason.map { Text($0).accessibilityHidden(true) }
                access.guidance(for: subject.resolved(in: locale), in: locale).map { Text(verbatim: $0) }
                label.updates.map { Text($0) }
            }.foregroundStyle(theme.colors.secondary).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Glyph(label.item.symbol)
        }.accessibilityElement(children: .combine).accessibilityValue(Text(access.title)).accessibilityFocused($focus, equals: .subject)
        if let reason = label.item.reason { entry.help(Text(reason)) } else { entry }
    }

    private func controls(run: ActionRun?, animates: Bool) -> some View {
        let title = Text(access.title)
        let row = HStackLayout(spacing: theme.spacing.sm)
        let column = VStackLayout(alignment: .trailing, spacing: theme.spacing.xs)
        let layout =
            switch choice {
            case .settings? where label != nil: prefersStackedText ? AnyLayout(column) : AnyLayout(LayoutThatFits(in: .horizontal, row, column))
            default: AnyLayout(row)
            }
        return layout {
            if let choice, let run {
                if choice == .settings, label != nil { title.foregroundStyle(theme.colors.secondary).accessibilityHidden(true) }
                let titles = (submission.runningChoice ?? choice).titles(settings: settingsTitle)
                let text = run.isRunning && (!animates || buttons.indicator == nil) ? titles.running : titles.idle
                AsyncActionButton(text, run: run, onFailure: onFailure, action: submission.submit(choice)).transformEnvironment(\.actionPresentation) { style in
                    style.indicator = animates ? style.indicator : nil
                    style.feedback.failure = animates ? style.feedback.failure : nil
                    style.failureAnnouncementPriority = nil
                }.accessibilityLabel(Text("\(Text(subject)), \(Text(titles.idle))", bundle: .module)).accessibilityFocused($focus, equals: .action)
            } else if let label {
                if access.reading == .granted {
                    Label {
                        title
                    } icon: {
                        (label.grantedSymbol ?? theme.statusSymbols[Notice.Severity.success.role]).map { source in
                            Glyph(source).symbolEffect(.bounce, options: .nonRepeating, value: bounce).symbolEffectsRemoved(!animates)
                        }
                    }.foregroundStyle(theme.colors.success).accessibilityHidden(true)
                } else {
                    title.foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
                }
            } else {
                indicator(access.reading, title).symbolEffect(.bounce, options: .nonRepeating, value: bounce).symbolEffectsRemoved(!animates).accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(subject)).accessibilityValue(title).accessibilityFocused($focus, equals: .subject)
            }
        }
    }

    // --- [FEEDBACK]

    private func report(_ feedback: Feedback?, since previous: Feedback?, run: ActionRun?, animates: Bool) {
        let current = submission.mounted && presentation.exposed && !activity.isPaused && label?.isCurrent() != false ? feedback : nil
        let continuing = current != nil && previous != nil && current?.run == previous?.run
        let prior = continuing ? submission.lastReadable : nil
        submission.lastReadable = current?.access.reading == .unavailable ? prior : current?.access
        switch (previous?.focus, choice) {
        case (.action?, nil) where continuing: focus = .subject
        default: ()
        }
        let change = current?.access.announcement(about: subject.resolved(in: locale), since: prior, in: locale)
        let message = change != nil && label?.claimAnnouncement() != false ? change : nil
        let granted = current?.access.reading == .granted
        switch current?.access.reading {
        case .granted? where animates && message != nil: bounce.toggle()
        default: ()
        }
        switch (message, label?.announce) {
        case (let message?, let announce?): announce(message)
        case (let message?, nil) where !granted || previous?.focus != .action && current?.focus != .subject:
            let priority = granted ? Notice.Severity.success.speech : Notice.Severity.failure.speech
            AccessibilityNotification.Announcement(AttributedString(message, attributes: AttributeContainer.accessibilitySpeechAnnouncementPriority(priority))).post()
        case (nil, _) where continuing && submission.owns(run) && previous?.failures != current?.failures:
            let failure = run?.statusMessage.flatMap { message in
                buttons.failureAnnouncementPriority.map { priority in AttributedString(message, attributes: AttributeContainer.accessibilitySpeechAnnouncementPriority(priority)) }
            }
            failure.map { AccessibilityNotification.Announcement($0) }?.post()
        default: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { var permissionPresentation: PermissionPresentation { PermissionPresentation(panel: panelPresentation, window: windowObserver) } }
