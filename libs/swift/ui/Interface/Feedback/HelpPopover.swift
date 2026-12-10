internal import Appearance
public import Foundation
public import Pointer
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct HelpPopover<Details: View>: View {
    private enum Presentation: Equatable {
        case hidden
        case preview
        case pinned
    }

    private let title: Text
    private let edge: Edge
    private let dwell: HoverDwell
    private let details: Details

    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.theme) private var theme

    @State private var presentation: Presentation = .hidden

    public init(
        _ title: Text? = nil,
        edge: Edge = .bottom,
        dwell: HoverDwell = .asymmetric,
        @ContentBuilder details: () -> Details,
    ) {
        self.title = title ?? Text(.details)
        self.edge = edge
        self.dwell = dwell
        self.details = details()
    }

    public init(
        _ title: LocalizedStringResource,
        edge: Edge = .bottom,
        dwell: HoverDwell = .asymmetric,
        @ContentBuilder details: () -> Details,
    ) {
        self.init(Text(title), edge: edge, dwell: dwell, details: details)
    }

    public var body: some View {
        let isPresentedBinding = Binding<Bool>(
            get: { isEnabled && appearsActive && presentation != .hidden },
            set: { presented in
                if !presented { presentation = .hidden }
            },
        )

        Button {
            presentation = presentation == .pinned ? .hidden : .pinned
        } label: {
            Label {
                title
            } icon: {
                Image(systemName: "info.circle")
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .foregroundStyle(theme.colors.secondary)
        .onAdmittedHover(dwell: dwell) { admitted in
            presentation =
                switch (isEnabled && appearsActive, admitted, presentation) {
                    case (false, _, .preview): .hidden
                    case (true, true, .hidden): .preview
                    case (true, false, .preview): .hidden
                    case (_, _, let current): current
                }
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { presentation = .hidden }
        }
        .onChange(of: appearsActive) { _, active in
            if !active, presentation == .preview { presentation = .hidden }
        }
        .onDisappear {
            presentation = .hidden
        }
        .popover(isPresented: isPresentedBinding, arrowEdge: edge) {
            let interactive = presentation == .pinned
            details
                .padding(theme.spacing.contentPadding)
                .allowsHitTesting(interactive)
                .accessibilityHidden(!interactive)
        }
    }
}
