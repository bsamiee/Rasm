public import Accessibility
internal import CasePathsCore
public import Color
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct Notice: Sendable {
    @MemberwiseInit(.public) public struct Severity: Hashable, CaseIterable, Sendable {
        public var role: SolvedColorScheme.Role
        public var label: LocalizedStringResource
        public var priority: Int = 0
        public var speech: AttributeScopes.AccessibilityAttributes.AnnouncementPriorityAttribute.Value = .low
        public var dismissesAutomatically: Bool = true

        public static let information = Self(role: .info, label: .information)
        public static let success = Self(role: .success, label: .success)
        public static let warning = Self(role: .warning, label: .warning, priority: 1, speech: .default, dismissesAutomatically: false)
        public static let failure = Self(role: .destructive, label: .error, priority: 2, speech: .high, dismissesAutomatically: false)
        public static let allCases = [information, success, warning, failure]

        public func hash(into hasher: inout Hasher) {
            hasher.combine(role)
            hasher.combine(label.key)
            hasher.combine(priority)
            hasher.combine(speech)
            hasher.combine(dismissesAutomatically)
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
            case .fraction(let value): value.unitFraction
            case .indeterminate: nil
            }
        }
    }

    @MemberwiseInit(.public) public struct Action: Sendable {
        @Init(.public, label: "_") fileprivate let title: LocalizedStringResource
        @Init(.public, default: nil) fileprivate let role: ButtonRole?
        @Init(.public, default: true) fileprivate let dismisses: Bool
        @Init(.public) fileprivate let perform: @MainActor @Sendable () -> Void
    }

    @Init(.public, label: "_") fileprivate let title: LocalizedStringResource
    @Init(.public) fileprivate let message: LocalizedStringResource?
    @Init(.public, default: Notice.Severity.information) fileprivate let severity: Severity
    @Init(.public) fileprivate let icon: SymbolSource?
    @Init(.public) fileprivate let details: LocalizedStringResource?
    @Init(.public) fileprivate let progress: Progress?
    @Init(.public, default: [Notice.Action]()) fileprivate let actions: [Action]

    fileprivate var allowsTimeout: Bool { severity.dismissesAutomatically && details == nil && progress == nil && actions.isEmpty }

    fileprivate var announcement: @Sendable (Locale) -> AttributedString {
        { [severity, title, message] locale in
            let (level, heading) = (severity.label.resolved(in: locale), title.resolved(in: locale))
            let detailed = message.map { message in LocalizedStringResource("\(level): \(heading). \(message.resolved(in: locale))", bundle: .module) }
            let summary = detailed ?? LocalizedStringResource("\(level): \(heading)", bundle: .module)
            return AttributedString(summary.resolved(in: locale), attributes: AttributeContainer.accessibilitySpeechAnnouncementPriority(severity.speech))
        }
    }
}

@MemberwiseInit(.public) public struct NoticeMetrics: Hashable, Sendable {
    public var overlayMaxWidth: CGFloat = 360
    public var automaticTimeout: Duration = .seconds(4)
    public var slideEdge: Edge = .bottom
    public var slideOffset: CGFloat? = nil
    public var swipeEdges: Set<Edge>? = nil
    public var inlineSurface: SurfaceStyle.Tier? = .opaque(.raisedSurface)
    public var overlaySurface: SurfaceStyle.Tier? = .panel
    public var corners: CornerRadii.Tier = .card
    public var dismissSymbol: SystemSymbol? = nil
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

    @State private var mount = UUID()
    @State private var isExpanded = false

    @FocusState private var keyboardFocus: ReadingTarget?

    @AccessibilityFocusState private var accessibilityFocus: ReadingTarget?

    public var body: some View {
        let traits = notice.severity
        let (colors, fonts, spacing) = (theme.colors, theme.typography, theme.spacing.item)
        let isReading = isEnabled && (isExpanded || keyboardFocus != nil || accessibilityFocus != nil)
        let (metrics, tier, card, dismiss): (NoticeMetrics, SurfaceStyle.Tier?, Overlay.Presentation?, (@MainActor () -> Void)?) =
            switch presentation {
            case .inline(let onDismiss): (theme.notice, theme.notice.inlineSurface, nil, onDismiss)
            case .overlay(let metrics): (metrics, metrics.overlaySurface, overlay, overlay.map { card in { @MainActor in card.dismiss() } })
            }

        let icon = (notice.icon ?? theme.statusSymbols[traits.role]).map { Glyph($0) }
        let title = reading(.heading) {
            Text(notice.title).font(fonts.headline).foregroundStyle(colors.primary).accessibilityLabel(Text("\(Text(traits.label)): \(Text(notice.title))", bundle: .module)).accessibilityAddTraits(
                .isHeader)
        }
        let close = dismiss.map { dismiss in reading(.dismiss) { IconButton(Text(.dismiss), icon: .artwork(.symbol(metrics.dismissSymbol ?? theme.symbols.close)), action: dismiss) } }
        let details = notice.details.map { details in
            reading(.disclosure) {
                DisclosureGroup(.details, isExpanded: $isExpanded) { reading(.details) { Text(details).font(fonts.footnote).foregroundStyle(colors.secondary).textSelection(.enabled) } }
                    .foregroundStyle(colors.primary)
            }
        }
        let actions = LayoutThatFits(in: .horizontal, HStackLayout(spacing: spacing), VStackLayout(alignment: .leading, spacing: spacing)) {
            ForEach(notice.actions.enumerated(), id: \.offset) { offset, action in
                let close = action.dismisses ? card.map { card in { @MainActor in card.dismissUnlessReplaced() } } : nil
                reading(.action(offset)) {
                    Button(action.title, role: action.role) {
                        action.perform()
                        close?()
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
            .onChange(of: isReading, initial: true) { card?.holdReading(isReading, by: mount) }.onDisappear { card?.holdReading(false, by: mount) }.accessibilityElement(children: .contain)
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
        let base = overlay ?? Overlay(.toast) { toast in toast.transition = { SlideTransition.slide(toward: metrics.slideEdge, distance: metrics.slideOffset).combined(with: .opacity) } }
        let (timeout, isAutomatic): (Duration?, Bool) =
            switch lifetime {
            case .after(let duration): (duration, false)
            case .automatic where base.timeout != nil: (base.timeout, false)
            case .automatic where notice.allowsTimeout: (metrics.automaticTimeout, true)
            case .automatic, .persistent: (nil, false)
            }
        let shown = Overlay(base) { shown in
            shown.priority = base.priority == .zero ? notice.severity.priority : base.priority
            (shown.timeout, shown.maxWidth) = (timeout, shown.maxWidth ?? .points(metrics.overlayMaxWidth))
            shown.pausesTimeoutFor = shown.pausesTimeoutFor ?? (isAutomatic ? [.voiceOver, .switchControl] : nil)
            let edges = metrics.swipeEdges.map { Edge.Set($0.map(Edge.Set.init)) } ?? (shown.placement.window.map { $0.y < 0.5 } == true ? .top : .trailing)
            shown.swipe = shown.swipe ?? (edges.isEmpty ? nil : Overlay.Swipe(toward: edges))
            shown.announcement = announces ? shown.announcement : nil
        }
        return present(shown, replacing: previous, announcing: announces ? notice.announcement : nil) { NoticeBanner(notice: notice, presentation: .overlay(metrics)) }
    }
}
