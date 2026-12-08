public import AppKit
public import Foundation
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct TogglePills<Content: View>: View {
    private let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        HStack(spacing: 3) {
            content
        }
        .toggleStyle(.button)
        .buttonBorderShape(.capsule)
        .padding(3)
        .interfaceMaterial(.floating, in: Capsule())
        .accessibilityElement(children: .contain)
    }
}

public struct MixedCheckbox: NSViewRepresentable {
    private let title: LocalizedStringResource

    @Binding private var state: NSControl.StateValue
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale

    public init(_ title: LocalizedStringResource, state: Binding<NSControl.StateValue>) {
        self.title = title
        _state = state
    }

    public func makeNSView(context: Context) -> NSButton {
        let button = NSButton(checkboxWithTitle: "", target: context.coordinator, action: #selector(Coordinator.change(_:)))
        button.allowsMixedState = true
        return button
    }

    public func updateNSView(_ button: NSButton, context: Context) {
        var localizedTitle = title
        localizedTitle.locale = locale
        button.title = String(localized: localizedTitle)
        button.state = state
        button.isEnabled = isEnabled
        button.controlSize = NSControl.ControlSize(controlSize) ?? .regular
        context.coordinator.state = $state
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(state: $state)
    }

    @MainActor
    public final class Coordinator: NSObject {
        var state: Binding<NSControl.StateValue>

        init(state: Binding<NSControl.StateValue>) {
            self.state = state
        }

        @objc func change(_ sender: NSButton) {
            state.wrappedValue = sender.state
            sender.state = state.wrappedValue
        }
    }
}
