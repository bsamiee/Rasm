internal import Accessibility
public import Color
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

    fileprivate var announcement: @Sendable (Locale) -> AttributedString {
        { [severity, title, message] locale in
            let (level, heading) = (severity.traits.label.resolved(in: locale), title.resolved(in: locale))
            let detailed = message.map { message in LocalizedStringResource("\(level): \(heading). \(message.resolved(in: locale))", bundle: .module) }
            let summary = detailed ?? LocalizedStringResource("\(level): \(heading)", bundle: .module)
            return AttributedString(summary.resolved(in: locale), attributes: AttributeContainer.accessibilitySpeechAnnouncementPriority(severity.traits.speech))
        }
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
    public var inlineSurface: SurfaceStyle.Tier? = .opaque(.raisedSurface)
    public var overlaySurface: SurfaceStyle.Tier? = .panel
    public var corners: CornerRadii.Tier = .card
    public var dismissSymbol: String = "xmark"
}

public struct NoticeBanner: View {
    fileprivate enum Presentation {
        case inline(onDismiss: (@MainActor () -> Void)?)
        case overlay(NoticeMetrics)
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
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverEnabled
    @Environment(\.accessibilitySwitchControlEnabled) private var isSwitchControlEnabled

    @State private var mount = UUID()
    @State private var isExpanded = false

    @FocusState private var keyboardFocus: ReadingTarget?

    @AccessibilityFocusState private var accessibilityFocus: ReadingTarget?

    public var body: some View {
        let traits = notice.severity.traits
        let (colors, fonts, spacing) = (theme.colors, theme.typography, theme.spacing.item)
        let isReading = isEnabled && (isExpanded || keyboardFocus != nil || accessibilityFocus != nil)
        let isAssisted = isVoiceOverEnabled || isSwitchControlEnabled
        let (metrics, tier, card, dismiss): (NoticeMetrics, SurfaceStyle.Tier?, Overlay.Presentation?, (@MainActor () -> Void)?) =
            switch presentation {
            case .inline(let onDismiss): (theme.notice, theme.notice.inlineSurface, nil, onDismiss)
            case .overlay(let metrics): (metrics, metrics.overlaySurface, overlay, overlay.map { card in { @MainActor in card.dismiss() } })
            }

        let icon = (notice.image ?? traits.role.status.symbol.map(Image.init(systemName:)))?.accessibilityHidden(true)
        let title = reading(.heading) {
            Text(notice.title).font(fonts.headline).foregroundStyle(colors.primary).accessibilityLabel(Text("\(Text(traits.label)): \(Text(notice.title))", bundle: .module)).accessibilityAddTraits(
                .isHeader)
        }
        let close = dismiss.map { dismiss in reading(.dismiss) { IconButton(LocalizedStringResource.dismiss, systemImage: metrics.dismissSymbol, action: dismiss) } }
        let details = notice.details.map { details in
            reading(.disclosure) {
                DisclosureGroup(.details, isExpanded: $isExpanded) { reading(.details) { Text(details).font(fonts.footnote).foregroundStyle(colors.secondary).textSelection(.enabled) } }
                    .foregroundStyle(colors.primary)
            }
        }
        let actions = LayoutThatFits(in: .horizontal, HStackLayout(spacing: spacing), VStackLayout(alignment: .leading, spacing: spacing)) {
            ForEach(notice.actions.enumerated(), id: \.offset) { offset, action in
                reading(.action(offset)) {
                    Button(action.title, role: action.role) {
                        action.perform()
                        card?.dismissUnlessReplaced()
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
            notice.progress.map { progress in reading(.progress) { ProgressView(value: progress.value).progressViewStyle(.meter(.init(tint: traits.role))).accessibilityLabel(Text(.loading)) } }
            details
            notice.actions.isEmpty ? nil : actions
        }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).padding(theme.spacing.contentPadding).surface(tier, in: theme.surfaceShape(metrics.corners))
            .onChange(of: isReading, initial: true) { card?.holdReading(isReading, by: mount) }.onChange(of: isAssisted, initial: true) { card?.holdAutomaticTimeout(isAssisted, by: mount) }
            .onDisappear {
                card?.holdReading(false, by: mount)
                card?.holdAutomaticTimeout(nil, by: mount)
            }.accessibilityElement(children: .contain)
    }

    private func reading(_ target: ReadingTarget, @ContentBuilder content: () -> some View) -> some View {
        content().focused($keyboardFocus, equals: target).accessibilityFocused($accessibilityFocus, equals: target)
    }
}

extension NoticeBanner { public init(_ notice: Notice, onDismiss: (@MainActor () -> Void)? = nil) { self.init(notice: notice, presentation: .inline(onDismiss: onDismiss)) } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OverlayController {
    @discardableResult public func presentNotice(
        _ notice: Notice, replacing previous: Overlay.Presentation? = nil, overlay: Overlay? = nil, lifetime: Notice.Lifetime = .automatic, announces: Bool = true, metrics: NoticeMetrics? = nil
    ) -> Overlay.Presentation {
        let metrics = metrics ?? scope.theme.notice
        let base = overlay ?? Overlay(.toast) { toast in toast.transition = { AnyTransition(SlideTransition.slide(toward: .bottom, distance: metrics.slideOffset).combined(with: .opacity)) } }
        let (timeout, isAutomatic): (Duration?, Bool?) =
            switch (lifetime, notice.severity, notice.details, notice.progress, notice.actions.isEmpty) {
            case (.after(let duration), _, _, _, _): (duration, nil)
            case (.automatic, .information, nil, nil, true), (.automatic, .success, nil, nil, true): (metrics.automaticTimeout, true)
            case (.automatic, _, _, _, _), (.persistent, _, _, _, _): (nil, nil)
            }
        let shown = Overlay(base) { shown in
            (shown.priority, shown.timeout, shown.maxWidth) = (notice.severity.traits.priority, timeout, shown.maxWidth ?? .points(metrics.overlayMaxWidth))
            shown.swipe = shown.swipe ?? Overlay.Swipe(toward: shown.placement.point.map { $0.y < 0.5 } == true ? .top : .trailing)
            shown.announcement = announces ? shown.announcement : nil
        }
        return present(shown, replacing: previous, holdsAutomaticTimeout: isAutomatic, announcing: announces ? notice.announcement : nil) {
            NoticeBanner(notice: notice, presentation: .overlay(metrics))
        }
    }
}
