internal import Accessibility
internal import Appearance
public import Foundation
public import Overlays
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct Notice: Sendable {
    // --- [SEVERITY]

    public enum Severity: Hashable, CaseIterable, Sendable {
        case information
        case success
        case warning
        case failure

        var traits: (symbol: String, role: Palette.Role, priority: Int, label: LocalizedStringResource) {
            switch self {
                case .information: ("info.circle.fill", .info, 0, .information)
                case .success: ("checkmark.circle.fill", .success, 0, .success)
                case .warning: ("exclamationmark.triangle.fill", .warning, 1, .warning)
                case .failure: ("xmark.octagon.fill", .destructive, 2, .error)
            }
        }
    }

    // --- [LIFETIME]

    public enum Lifetime: Equatable, Sendable {
        case automatic
        case persistent
        case after(Duration)
    }

    // --- [ACTION]

    public struct Action: Sendable {
        public let title: LocalizedStringResource
        public let perform: @MainActor @Sendable () -> Void

        public init(_ title: LocalizedStringResource, perform: @escaping @MainActor @Sendable () -> Void) {
            self.title = title
            self.perform = perform
        }
    }

    // --- [CONTENT]

    public let title: LocalizedStringResource
    public let message: LocalizedStringResource?
    public let severity: Severity
    public let details: LocalizedStringResource?
    public let progress: Double?
    public let action: Action?

    public init(
        _ title: LocalizedStringResource,
        message: LocalizedStringResource? = nil,
        severity: Severity = .information,
        details: LocalizedStringResource? = nil,
        progress: Double? = nil,
        action: Action? = nil,
    ) {
        self.title = title
        self.message = message
        self.severity = severity
        self.details = details
        self.progress = progress.flatMap { value in value.isFinite ? min(max(value, 0), 1) : nil }
        self.action = action
    }

    var automaticTimeout: Duration? {
        switch (severity, progress, action, details) {
            case (.information, nil, nil, nil), (.success, nil, nil, nil): .seconds(4)
            default: nil
        }
    }

    var announcement: AttributedString {
        let level = String(localized: severity.traits.label)
        let titleText = String(localized: title)
        let summary =
            if let message {
                String(localized: "\(level): \(titleText). \(String(localized: message))", bundle: .module)
            } else {
                String(localized: "\(level): \(titleText)", bundle: .module)
            }
        var attributed = AttributedString(summary)
        attributed.accessibilitySpeechAnnouncementPriority =
            switch severity {
                case .information, .success: .low
                case .warning: .default
                case .failure: .high
            }
        return attributed
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OverlayController {
    @discardableResult
    public func presentNotice(
        _ notice: Notice,
        replacing previous: OverlayHandle<Void>? = nil,
        lane: OverlayLane = .toast,
        lifetime: Notice.Lifetime = .automatic,
        announces: Bool = true,
    ) -> OverlayHandle<Void> {
        let traits = notice.severity.traits
        let timeout: Duration? =
            switch lifetime {
                case .automatic: notice.automaticTimeout
                case .persistent: nil
                case .after(let duration): duration
            }
        let descriptor = OverlayDescriptor<Void>(
            lane: lane,
            priority: traits.priority,
            timeout: timeout,
            transition: .slide(edge: .bottom, offset: 12),
            announcement: announces ? notice.announcement : nil,
        )
        return present(descriptor, replacing: previous) {
            NoticeBanner(overlay: notice)
                .frame(maxWidth: 360)
                .padding()
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct NoticeBanner: View {
    private enum Presentation {
        case inline(onDismiss: (@MainActor () -> Void)?)
        case overlay

        var surfaceTier: SurfaceTier {
            switch self {
                case .inline: .opaque(.raisedSurface)
                case .overlay: .panel
            }
        }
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

    private let notice: Notice
    private let presentation: Presentation

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.overlayContext) private var overlayContext

    @State private var isExpanded = false
    @FocusState private var keyboardFocus: ReadingTarget?
    @AccessibilityFocusState private var accessibilityFocus: ReadingTarget?

    public init(_ notice: Notice, onDismiss: (@MainActor () -> Void)? = nil) {
        self.notice = notice
        self.presentation = .inline(onDismiss: onDismiss)
    }

    fileprivate init(overlay notice: Notice) {
        self.notice = notice
        self.presentation = .overlay
    }

    public var body: some View {
        let readingHeld = isEnabled && (keyboardFocus != nil || accessibilityFocus != nil || isExpanded)
        let shape = theme.radii.concentricShape(tier: .card)

        contentLayout
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(theme.spacing.contentPadding)
            .surface(presentation.surfaceTier, in: shape)
            .onChange(of: readingHeld, initial: true) { _, held in
                overlayContext?.setReadingHeld(held)
            }
            .onDisappear {
                overlayContext?.setReadingHeld(false)
            }
            .accessibilityElement(children: .contain)
    }

    private var contentLayout: some View {
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            headerRow
            if let message = notice.message {
                Text(message)
                    .font(theme.typography.callout)
                    .foregroundStyle(theme.colors.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityFocused($accessibilityFocus, equals: .message)
            }
            if let progress = notice.progress {
                ProgressView(value: progress)
                    .progressViewStyle(.meter(tone: notice.severity.traits.role))
                    .accessibilityFocused($accessibilityFocus, equals: .progress)
            }
            if let details = notice.details {
                DisclosureGroup(.details, isExpanded: $isExpanded) {
                    Text(details)
                        .font(theme.typography.footnote)
                        .foregroundStyle(theme.colors.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityFocused($accessibilityFocus, equals: .details)
                }
                .foregroundStyle(theme.colors.primary)
                .focused($keyboardFocus, equals: .disclosure)
                .accessibilityFocused($accessibilityFocus, equals: .disclosure)
            }
            actionButton
        }
    }

    private var headerRow: some View {
        let traits = notice.severity.traits
        let icon = Image(systemName: traits.symbol)
            .foregroundStyle(theme.colors[traits.role])
            .accessibilityHidden(true)
        let titleView = Text(notice.title)
            .font(theme.typography.heading)
            .foregroundStyle(theme.colors.primary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(Text("\(Text(traits.label)): \(Text(notice.title))", bundle: .module))
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($accessibilityFocus, equals: .heading)
        let stacked = VStack(alignment: .leading, spacing: theme.spacing.item) {
            HStack(spacing: theme.spacing.item) {
                icon
                Spacer(minLength: 0)
                dismissButton
            }
            titleView.frame(maxWidth: .infinity, alignment: .leading)
        }

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: theme.spacing.item) {
                        icon
                        titleView
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        dismissButton
                    }
                    stacked
                }
            }
        }
    }

    @ContentBuilder
    private var actionButton: some View {
        if let action = notice.action {
            Button {
                action.perform()
                if case .overlay = presentation {
                    overlayContext?.dismissUnlessBeingReplaced()
                }
            } label: {
                Text(action.title)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .focused($keyboardFocus, equals: .action)
            .accessibilityFocused($accessibilityFocus, equals: .action)
        }
    }

    private var dismissAction: (@MainActor () -> Void)? {
        switch presentation {
            case .inline(let onDismiss): onDismiss
            case .overlay: overlayContext.map { context in { @MainActor in context.dismiss() } }
        }
    }

    @ContentBuilder
    private var dismissButton: some View {
        if let dismissAction {
            Button(.dismiss, systemImage: "xmark", action: dismissAction)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(Text(.dismiss))
                .focused($keyboardFocus, equals: .dismiss)
                .accessibilityFocused($accessibilityFocus, equals: .dismiss)
        }
    }
}
