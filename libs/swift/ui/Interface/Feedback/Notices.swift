import Accessibility
public import Foundation
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

public struct Notice: Sendable {
    // --- [SEVERITY]

    public enum Severity: Sendable {
        case information, success, warning, failure

        var appearance: (symbol: String, role: InterfacePalette.Role, priority: Int, label: LocalizedStringResource) {
            switch self {
                case .information: ("info.circle.fill", .info, 0, .information)
                case .success: ("checkmark.circle.fill", .success, 0, .success)
                case .warning: ("exclamationmark.triangle.fill", .warning, 1, .warning)
                case .failure: ("xmark.octagon.fill", .destructive, 2, .error)
            }
        }
    }

    // --- [LIFETIME]

    public enum Lifetime: Sendable {
        case automatic
        case persistent
        case after(Duration)
    }

    // --- [CONTENT]

    public struct Action: Sendable {
        let title: LocalizedStringResource
        let perform: @MainActor @Sendable () -> Void

        public init(_ title: LocalizedStringResource, perform: @escaping @MainActor @Sendable () -> Void) {
            self.title = title
            self.perform = perform
        }
    }

    let title: LocalizedStringResource
    let message: LocalizedStringResource?
    let severity: Severity
    let details: LocalizedStringResource?
    let progress: Progress?
    let action: Action?

    public init(
        _ title: LocalizedStringResource,
        message: LocalizedStringResource? = nil,
        severity: Severity = .information,
        details: LocalizedStringResource? = nil,
        progress: Progress? = nil,
        action: Action? = nil,
    ) {
        self.title = title
        self.message = message
        self.severity = severity
        self.details = details
        self.progress = progress
        self.action = action
    }

    // --- [OVERLAY]

    var automaticTimeout: Duration? {
        switch (severity, progress, action, details) {
            case (.information, nil, nil, nil), (.success, nil, nil, nil): .seconds(4)
            default: nil
        }
    }

    var announcement: AttributedString {
        let level = String(localized: severity.appearance.label)
        let title = String(localized: self.title)
        let summary =
            if let message {
                String(localized: "\(level): \(title). \(String(localized: message))", bundle: .module)
            } else {
                String(localized: "\(level): \(title)", bundle: .module)
            }
        var announcement = AttributedString(summary)
        announcement.accessibilitySpeechAnnouncementPriority =
            switch severity {
                case .information, .success: .low
                case .warning: .default
                case .failure: .high
            }
        return announcement
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct NoticeBanner: View {
    // --- [PRESENTATION]

    private enum Presentation {
        case inline(onDismiss: (@MainActor () -> Void)?)
        case overlay

        var material: InterfaceMaterial {
            switch self {
                case .inline: .track
                case .overlay: .floating
            }
        }
    }

    private let notice: Notice
    private let presentation: Presentation
    @Environment(\.self) private var environment
    @Environment(\.overlayHandle) private var overlayHandle

    public init(_ notice: Notice, onDismiss: (@MainActor () -> Void)? = nil) {
        self.notice = notice
        self.presentation = .inline(onDismiss: onDismiss)
    }

    fileprivate init(overlay notice: Notice) {
        self.notice = notice
        self.presentation = .overlay
    }

    // --- [READING]

    private enum ReadingTarget: Hashable {
        case heading, message, progress, disclosure, details, action, dismiss
    }

    @State private var isExpanded = false
    @FocusState private var keyboardFocus: ReadingTarget?
    @AccessibilityFocusState private var accessibilityFocus: ReadingTarget?

    // --- [CONTENT]

    public var body: some View {
        let theme = environment.interfaceTheme
        let material = presentation.material
        let fill = material.opaqueFill(in: environment)
        let readingHeld = environment.isEnabled && (keyboardFocus != nil || accessibilityFocus != nil || isExpanded)
        layout(on: fill?.resolve(in: environment))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(theme.metrics.contentPadding ?? 12)
            .modifier(InterfaceMaterialModifier(material: material, outline: theme.metrics.surfaceShape, opaqueFill: fill))
            .onChange(of: readingHeld, initial: true) { _, held in overlayHandle?.setReadingHeld(held) }
            .onDisappear { overlayHandle?.setReadingHeld(false) }
    }

    @ViewBuilder private func layout(on fill: Color.Resolved?) -> some View {
        let theme = environment.interfaceTheme
        let spacing = theme.metrics.itemSpacing
        let primary =
            fill.map { AnyShapeStyle(theme.colors.foreground(theme.colors.primary, onOpaque: $0, in: environment)) }
            ?? AnyShapeStyle(HierarchicalShapeStyle.primary)
        let header = header(on: fill, foreground: primary)
        let content = self.content(on: fill, foreground: primary)
        let action = actionButton
        switch presentation {
            case .inline:
                VStack(alignment: .leading, spacing: spacing) {
                    header
                    content
                    action
                }
            case .overlay:
                PanelContent(spacing: spacing ?? .zero, header: { header }, content: { content }, footer: { action })
        }
    }

    @ViewBuilder private func content(on fill: Color.Resolved?, foreground: AnyShapeStyle) -> some View {
        let theme = environment.interfaceTheme
        if notice.message != nil || notice.progress != nil || notice.details != nil {
            VStack(alignment: .leading, spacing: theme.metrics.itemSpacing) {
                if let message = notice.message {
                    let style =
                        fill.map { AnyShapeStyle(theme.colors.foreground(theme.colors.secondary, onOpaque: $0, in: environment)) }
                        ?? AnyShapeStyle(HierarchicalShapeStyle.secondary)
                    Text(message)
                        .font(theme.typography.reading(in: environment.font))
                        .foregroundStyle(style)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityFocused($accessibilityFocus, equals: .message)
                }
                if let progress = notice.progress {
                    ProgressView(progress)
                        .labelsHidden()
                        .accessibilityLabel(Text(notice.title))
                        .accessibilityFocused($accessibilityFocus, equals: .progress)
                }
                if let details = notice.details {
                    DisclosureGroup(.details, isExpanded: $isExpanded) {
                        Text(details)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityFocused($accessibilityFocus, equals: .details)
                    }
                    .foregroundStyle(foreground)
                    .focused($keyboardFocus, equals: .disclosure)
                    .accessibilityFocused($accessibilityFocus, equals: .disclosure)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func header(on fill: Color.Resolved?, foreground: AnyShapeStyle) -> some View {
        let theme = environment.interfaceTheme
        let spacing = theme.metrics.itemSpacing
        let appearance = notice.severity.appearance
        let tint = theme.colors[appearance.role]
        let icon = Image(systemName: appearance.symbol)
            .foregroundStyle(fill.map { theme.colors.foreground(tint, onOpaque: $0, in: environment, for: .graphic) } ?? tint)
            .accessibilityHidden(true)
        let heading = heading(foreground: foreground)
        let dismiss = dismissButton
        let stackedHeader = VStack(alignment: .leading, spacing: spacing) {
            HStack(spacing: spacing) {
                icon
                Spacer(minLength: 0)
                dismiss
            }
            heading
        }
        if environment.dynamicTypeSize.isAccessibilitySize {
            stackedHeader
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: spacing) {
                    icon
                    heading
                    dismiss
                }
                stackedHeader
            }
        }
    }

    private func heading(foreground: AnyShapeStyle) -> some View {
        let theme = environment.interfaceTheme
        let severity = notice.severity.appearance.label
        return Text(notice.title)
            .font(theme.typography.heading)
            .foregroundStyle(foreground)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(Text("\(Text(severity)): \(Text(notice.title))", bundle: .module))
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($accessibilityFocus, equals: .heading)
    }

    @ViewBuilder private var actionButton: some View {
        if let action = notice.action {
            let handle = overlayHandle
            Button {
                action.perform()
                if case .overlay = presentation { handle?.dismissUnlessBeingReplaced() }
            } label: {
                Text(action.title)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .focused($keyboardFocus, equals: .action)
            .accessibilityFocused($accessibilityFocus, equals: .action)
        }
    }

    @ViewBuilder private var dismissButton: some View {
        let dismiss: (@MainActor () -> Void)? =
            switch presentation {
                case .inline(let onDismiss): onDismiss
                case .overlay: overlayHandle?.dismiss
            }
        if let dismiss {
            let label: LocalizedStringResource = .dismiss
            Button(label, systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(label)
                .focused($keyboardFocus, equals: .dismiss)
                .accessibilityFocused($accessibilityFocus, equals: .dismiss)
        }
    }
}

extension OverlayController {
    @discardableResult
    public func presentNotice(
        _ notice: Notice,
        replacing previous: OverlayHandle? = nil,
        lifetime: Notice.Lifetime = .automatic,
        announces: Bool = true,
    ) -> OverlayHandle {
        let appearance = notice.severity.appearance
        let timeout: Duration? =
            switch lifetime {
                case .automatic: notice.automaticTimeout
                case .persistent: nil
                case .after(let duration): duration
            }
        return present(
            OverlayConfiguration(
                spokenAnnouncement: announces ? notice.announcement : nil,
                alignment: .bottomTrailing,
                priority: appearance.priority,
                timeout: timeout,
            ),
            replacing: previous,
        ) {
            NoticeBanner(overlay: notice)
                .frame(maxWidth: 360)
                .padding()
        }
    }
}
