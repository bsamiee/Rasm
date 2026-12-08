import Foundation
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

public struct HelpDetails<Details: View>: View {
    // --- [PRESENTATION]

    private struct Preview: Equatable, Sendable {
        let title: Text
        let delay: Duration
    }

    private enum Presentation: Equatable, Sendable {
        case waiting(Preview, UUID)
        case preview(Preview)
        case expanded
    }

    private let title: Text
    private let details: Details
    private let hoverDelay: Duration?
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false
    @State private var presentation: Presentation?

    public init(_ title: Text? = nil, hoverDelay: Duration? = nil, @ContentBuilder details: () -> Details) {
        self.title = title ?? Text(.details)
        self.details = details()
        self.hoverDelay = hoverDelay.map { max(.zero, $0) }
    }

    public var body: some View {
        let preview = isHovered && isEnabled && appearsActive ? hoverDelay.map { delay in Preview(title: title, delay: delay) } : nil
        let pending: Presentation? =
            if case .waiting(let requested, _) = presentation, requested == preview {
                presentation
            } else {
                nil
            }
        Group {
            if hoverDelay == nil {
                trigger.help(title)
            } else {
                trigger
            }
        }
        .onAdmittedHover { isHovered = $0 }
        .onChange(of: preview) { _, preview in
            guard presentation != .expanded else { return }
            presentation = preview.map { .waiting($0, UUID()) }
        }
        .task(id: pending) {
            guard case .waiting(let requested, _) = pending else { return }
            do {
                try await Task.sleep(for: requested.delay)
            } catch {
                return
            }
            guard !Task.isCancelled, presentation == pending else { return }
            presentation = .preview(requested)
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { presentation = nil }
        }
        .onDisappear {
            isHovered = false
            presentation = nil
        }
        .popover(
            isPresented: Binding(
                get: {
                    switch presentation {
                        case .expanded: isEnabled
                        case .preview(let presented): presented == preview
                        case .waiting, nil: false
                    }
                },
                set: { presented in
                    guard !presented else { return }
                    if case .waiting = presentation { return }
                    presentation = nil
                },
            )
        ) {
            let expanded = presentation == .expanded
            details
                .padding()
                .allowsHitTesting(expanded)
                .accessibilityHidden(!expanded)
        }
    }

    // --- [TRIGGER]

    private var trigger: some View {
        Button {
            presentation = presentation == .expanded ? nil : .expanded
        } label: {
            Label {
                title
            } icon: {
                Image(systemName: "info.circle")
            }
        }
        .labelStyle(.iconOnly)
    }
}
