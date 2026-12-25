internal import Accessibility
internal import AppKit
internal import Color
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct Notice: Sendable {
    public enum Severity: Hashable, CaseIterable, Sendable {
        case information
        case success
        case warning
        case failure

        fileprivate var traits: (role: SolvedColorScheme.Role, priority: Int, speech: AttributeScopes.AccessibilityAttributes.AnnouncementPriorityAttribute.Value, label: LocalizedStringResource) {
            switch self {
            case .information: (.info, 0, .low, .information)
            case .success: (.success, 0, .low, .success)
            case .warning: (.warning, 1, .default, .warning)
            case .failure: (.destructive, 2, .high, .error)
            }
        }
    }

    public enum Lifetime: Equatable, Sendable {
        case automatic
        case persistent
        case after(Duration)
    }

    public enum Progress: Equatable, Sendable {
        case indeterminate
        case fraction(Double)

        fileprivate var value: Double? {
            switch self {
            case .fraction(let value) where value.isFinite: min(1, max(0, value))
            case .fraction, .indeterminate: nil
            }
        }
    }

    @MemberwiseInit(.public) public struct Action: Sendable {
        @Init(.public, label: "_") fileprivate let title: LocalizedStringResource
        @Init(.public, default: nil) fileprivate let role: ButtonRole?
        @Init(.public) fileprivate let perform: @MainActor @Sendable () -> Void
    }

    fileprivate let title: LocalizedStringResource
    fileprivate let message: LocalizedStringResource?
    fileprivate let severity: Severity
    fileprivate let image: Image?
    fileprivate let details: LocalizedStringResource?
    let progress: Progress?
    fileprivate let actions: [Action]

    fileprivate var announcement: AttributedString {
        let traits = severity.traits
        let (level, heading) = (String(localized: traits.label), String(localized: title))
        let summary = message.map { message in String(localized: "\(level): \(heading). \(String(localized: message))", bundle: .module) } ?? String(localized: "\(level): \(heading)", bundle: .module)
        return AttributedString(summary, attributes: AttributeContainer.accessibilitySpeechAnnouncementPriority(traits.speech))
    }
}

extension Notice {
    public init(
        _ title: LocalizedStringResource, message: LocalizedStringResource? = nil, severity: Severity = .information, image: Image? = nil, details: LocalizedStringResource? = nil,
        progress: Progress? = nil, actions: [Action] = []
    ) { self.init(title: title, message: message, severity: severity, image: image, details: details, progress: progress.map { $0.value.map(Progress.fraction) ?? .indeterminate }, actions: actions) }
}

@MemberwiseInit(.public) public struct NoticeMetrics: Hashable, Sendable {
    public var overlayMaxWidth: CGFloat = 360
    public var automaticTimeout: Duration = .seconds(4)
    public var slideOffset: CGFloat? = nil
}

public struct NoticeBanner: View {
    fileprivate enum Presentation {
        case inline(onDismiss: (@MainActor () -> Void)?)
        case overlay
    }

    private enum ReadingTarget: Hashable {
        case heading
        case message
        case progress
        case disclosure
        case details
        case action(Int)
        case dismiss
    }

    fileprivate let notice: Notice
    fileprivate let presentation: Presentation

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.overlayPresentation) private var overlay

    @State private var isExpanded = false
    @FocusState private var keyboardFocus: ReadingTarget?
    @AccessibilityFocusState private var accessibilityFocus: ReadingTarget?

    public var body: some View {
        let traits = notice.severity.traits
        let (colors, fonts, spacing) = (theme.colors, theme.typography, theme.spacing.item)
        let isReading = isEnabled && (isExpanded || keyboardFocus != nil || accessibilityFocus != nil)
        let (tier, dismiss, complete): (SurfaceStyle.Tier, (@MainActor () -> Void)?, (@MainActor () -> Void)?) =
            switch presentation {
            case .inline(let onDismiss): (.opaque(.raisedSurface), onDismiss, nil)
            case .overlay: (.panel, overlay.map { context in { @MainActor in context.dismiss() } }, overlay.map { context in { @MainActor in context.dismissUnlessReplaced() } })
            }

        let icon = notice.image?.accessibilityHidden(true) ?? traits.role.status.symbol.map { Image(systemName: $0).accessibilityHidden(true) }
        let title = reading(.heading) {
            Text(notice.title).font(fonts.headline).foregroundStyle(colors.primary).accessibilityLabel(Text("\(Text(traits.label)): \(Text(notice.title))", bundle: .module)).accessibilityAddTraits(
                .isHeader)
        }
        let close = dismiss.map { dismiss in reading(.dismiss) { Button(.dismiss, systemImage: "xmark", action: dismiss).labelStyle(.iconOnly).buttonStyle(.borderless).help(Text(.dismiss)) } }
        let details = notice.details.map { details in
            reading(.disclosure) {
                DisclosureGroup(.details, isExpanded: $isExpanded) { reading(.details) { Text(details).font(fonts.footnote).foregroundStyle(colors.secondary).textSelection(.enabled) } }
                    .foregroundStyle(colors.primary)
            }
        }
        let actions = LayoutThatFits(in: .horizontal, HStackLayout(spacing: spacing), VStackLayout(alignment: .leading, spacing: spacing)) {
            ForEach(Array(notice.actions.enumerated()), id: \.offset) { offset, action in
                reading(.action(offset)) {
                    Button(action.title, role: action.role) {
                        action.perform()
                        complete?()
                    }
                }
            }
        }

        VStack(alignment: .leading, spacing: spacing) {
            HStack(alignment: .top, spacing: spacing) {
                icon?.font(fonts.headline).foregroundStyle(colors[traits.role])
                title.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                close
            }
            notice.message.map { message in reading(.message) { Text(message).font(fonts.callout).foregroundStyle(colors.secondary) } }
            notice.progress.map { progress in
                reading(.progress) { ProgressView(value: progress.value).progressViewStyle(.meter(tint: traits.role)).accessibilityLabel(Text("Loading", bundle: .module)) }
            }
            details
            notice.actions.isEmpty ? nil : actions
        }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).padding(theme.spacing.contentPadding).surface(tier, in: theme.surfaceShape(.card)).onChange(
            of: isReading, initial: true
        ) { overlay?.holdReading(isReading) }.onDisappear { overlay?.holdReading(false) }.accessibilityElement(children: .contain)
    }

    private func reading(_ target: ReadingTarget, @ContentBuilder content: () -> some View) -> some View {
        content().focused($keyboardFocus, equals: target).accessibilityFocused($accessibilityFocus, equals: target)
    }
}

extension NoticeBanner { public init(_ notice: Notice, onDismiss: (@MainActor () -> Void)? = nil) { self.init(notice: notice, presentation: .inline(onDismiss: onDismiss)) } }

private struct NoticeOverlayContainer: View {
    let notice: Notice

    @Environment(\.theme) private var theme

    var body: some View { NoticeBanner(notice: notice, presentation: .overlay).padding(theme.spacing.contentPadding) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OverlayController {
    @discardableResult public func presentNotice(
        _ notice: Notice, replacing previous: Overlay.Presentation? = nil, overlay: Overlay = .toast, lifetime: Notice.Lifetime = .automatic, announces: Bool = true, metrics: NoticeMetrics? = nil
    ) -> Overlay.Presentation {
        let metrics = metrics ?? scope.environment.configuredTheme.notice
        let edge: Edge = overlay.placement.point.map { $0.y < 0.5 } == true ? .top : .bottom
        let timeout: Duration? =
            switch (lifetime, notice.severity, notice.details, notice.progress, notice.actions.isEmpty) {
            case (.after(let duration), _, _, _, _): duration
            case (.automatic, .information, nil, nil, true), (.automatic, .success, nil, nil, true):
                NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled ? nil : metrics.automaticTimeout
            case (.automatic, _, _, _, _), (.persistent, _, _, _, _): nil
            }
        let shown = Overlay(overlay) { shown in
            (shown.priority, shown.timeout, shown.maxWidth) = (notice.severity.traits.priority, timeout, shown.maxWidth ?? .points(metrics.overlayMaxWidth))
            shown.swipe = shown.swipe ?? Overlay.Swipe(toward: edge == .top ? .top : .trailing)
            shown.transition = { AnyTransition(SlideTransition.slide(toward: edge, distance: metrics.slideOffset).combined(with: .opacity)) }
            shown.announcement = announces ? notice.announcement : nil
        }
        return present(shown, replacing: previous) { NoticeOverlayContainer(notice: notice) }
    }
}
