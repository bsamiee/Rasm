internal import Accessibility
public import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct Notice: Sendable {
    // --- [SEVERITY]

    public enum Severity: Hashable, CaseIterable, Sendable {
        case information
        case success
        case warning
        case failure

        fileprivate var traits: (role: Palette.Role, priority: Int, speech: AttributeScopes.AccessibilityAttributes.AnnouncementPriorityAttribute.Value, label: LocalizedStringResource) {
            switch self {
            case .information: (.info, 0, .low, .information)
            case .success: (.success, 0, .low, .success)
            case .warning: (.warning, 1, .default, .warning)
            case .failure: (.destructive, 2, .high, .error)
            }
        }
    }

    // --- [LIFETIME]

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

    // --- [CONTENT]

    fileprivate let title: LocalizedStringResource
    fileprivate let message: LocalizedStringResource?
    fileprivate let severity: Severity
    fileprivate let image: Image?
    fileprivate let details: LocalizedStringResource?
    let progress: Progress?
    fileprivate let action: (title: LocalizedStringResource, perform: @MainActor @Sendable () -> Void)?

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
        progress: Progress? = nil, action: (title: LocalizedStringResource, perform: @MainActor @Sendable () -> Void)? = nil
    ) { self.init(title: title, message: message, severity: severity, image: image, details: details, progress: progress.map { $0.value.map(Progress.fraction) ?? .indeterminate }, action: action) }
}

public struct NoticeMetrics: Equatable, Hashable, Sendable {
    public static let standard = Self()

    public var overlayMaxWidth: CGFloat
    public var automaticTimeout: Duration
    public var slideOffset: CGFloat

    public init(overlayMaxWidth: CGFloat = 360, automaticTimeout: Duration = .seconds(4), slideOffset: CGFloat = MotionScale.defaultSlideFadeOffset) {
        self.overlayMaxWidth = overlayMaxWidth.isFinite && overlayMaxWidth > 0 ? overlayMaxWidth : 360
        self.automaticTimeout = max(.zero, automaticTimeout)
        self.slideOffset = slideOffset.isFinite && slideOffset >= 0 ? slideOffset : MotionScale.defaultSlideFadeOffset
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var noticeMetrics: NoticeMetrics = .standard }

extension OverlayController {
    @discardableResult public func presentNotice(
        _ notice: Notice, replacing previous: OverlayHandle<Void>? = nil, lane: OverlayLane = .toast, lifetime: Notice.Lifetime = .automatic, announces: Bool = true, metrics: NoticeMetrics? = nil
    ) -> OverlayHandle<Void> {
        let defaults = metrics ?? .standard
        let timeout: Duration? =
            switch (lifetime, notice.severity, notice.details, notice.progress, notice.action) {
            case (.after(let duration), _, _, _, _): duration
            case (.automatic, .information, nil, nil, nil), (.automatic, .success, nil, nil, nil): defaults.automaticTimeout
            case (.automatic, _, _, _, _), (.persistent, _, _, _, _): nil
            }
        let descriptor = OverlayDescriptor<Void>(
            lane: lane, priority: notice.severity.traits.priority, timeout: timeout, transition: .slide(edge: .bottom, offset: defaults.slideOffset),
            announcement: announces ? notice.announcement : nil)
        return present(descriptor, replacing: previous) { NoticeOverlayContainer(notice: notice, maxWidth: metrics?.overlayMaxWidth) }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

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
        case action
        case dismiss
    }

    fileprivate let notice: Notice
    fileprivate let presentation: Presentation

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.overlayContext) private var overlayContext

    @State private var isExpanded = false
    @FocusState private var keyboardFocus: ReadingTarget?
    @AccessibilityFocusState private var accessibilityFocus: ReadingTarget?

    public var body: some View {
        let traits = notice.severity.traits
        let (colors, fonts, spacing) = (theme.colors, theme.typography, theme.spacing.item)
        let isReading = isEnabled && (isExpanded || keyboardFocus != nil || accessibilityFocus != nil)
        let (tier, dismiss, complete): (SurfaceTier, (@MainActor () -> Void)?, (@MainActor () -> Void)?) =
            switch presentation {
            case .inline(let onDismiss): (.opaque(.raisedSurface), onDismiss, nil)
            case .overlay: (.panel, overlayContext.map { context in { @MainActor in context.dismiss() } }, overlayContext.map { context in { @MainActor in context.dismissUnlessBeingReplaced() } })
            }

        let icon = notice.image?.accessibilityHidden(true) ?? traits.role.status.symbol.map { Image(systemName: $0).accessibilityHidden(true) }
        let title = reading(.heading) {
            Text(notice.title).font(fonts.heading).foregroundStyle(colors.primary).accessibilityLabel(Text("\(Text(traits.label)): \(Text(notice.title))", bundle: .module)).accessibilityAddTraits(
                .isHeader)
        }
        let close = dismiss.map { dismiss in reading(.dismiss) { Button(.dismiss, systemImage: "xmark", action: dismiss).labelStyle(.iconOnly).buttonStyle(.borderless).help(Text(.dismiss)) } }
        let details = notice.details.map { details in
            reading(.disclosure) {
                DisclosureGroup(.details, isExpanded: $isExpanded) { reading(.details) { Text(details).font(fonts.footnote).foregroundStyle(colors.secondary).textSelection(.enabled) } }
                    .foregroundStyle(colors.primary)
            }
        }
        let action = notice.action.map { action in
            reading(.action) {
                Button(action.title) {
                    action.perform()
                    complete?()
                }
            }
        }

        VStack(alignment: .leading, spacing: spacing) {
            HStack(alignment: .top, spacing: spacing) {
                icon?.font(fonts.heading).foregroundStyle(colors[traits.role])
                title.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                close
            }
            notice.message.map { message in reading(.message) { Text(message).font(fonts.callout).foregroundStyle(colors.secondary) } }
            notice.progress.map { progress in
                reading(.progress) { ProgressView(value: progress.value).progressViewStyle(.meter(tone: traits.role)).accessibilityLabel(Text("Loading", bundle: .module)) }
            }
            details
            action
        }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).padding(theme.spacing.contentPadding).surface(tier, in: theme.surfaceShape(.card)).onChange(
            of: isReading, initial: true
        ) { overlayContext?.setReadingHeld(isReading) }.onDisappear { overlayContext?.setReadingHeld(false) }.accessibilityElement(children: .contain)
    }

    private func reading(_ target: ReadingTarget, @ContentBuilder content: () -> some View) -> some View {
        content().focused($keyboardFocus, equals: target).accessibilityFocused($accessibilityFocus, equals: target)
    }
}

extension NoticeBanner { public init(_ notice: Notice, onDismiss: (@MainActor () -> Void)? = nil) { self.init(notice: notice, presentation: .inline(onDismiss: onDismiss)) } }

private struct NoticeOverlayContainer: View {
    let notice: Notice
    let maxWidth: CGFloat?

    @Environment(\.theme) private var theme
    @Environment(\.noticeMetrics) private var metrics

    var body: some View { NoticeBanner(notice: notice, presentation: .overlay).frame(maxWidth: maxWidth ?? metrics.overlayMaxWidth).padding(theme.spacing.contentPadding) }
}
