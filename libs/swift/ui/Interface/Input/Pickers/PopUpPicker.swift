internal import Algorithms
internal import AppKit
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct PopUpPicker<ID: Hashable, Options: View, Face: View>: View {
    private let title: LocalizedStringResource
    @Binding private var selection: ID
    private let options: Options
    private let label: Face

    @State private var isFocused = false

    public init(_ title: LocalizedStringResource, selection: Binding<ID>, @ContentBuilder options: () -> Options, @ContentBuilder label: () -> Face) {
        (self.title, _selection, self.options, self.label) = (title, selection, options(), label())
    }

    public var body: some View {
        label.accessibilityHidden(true).overlay { InvisibleHost(content: SystemPopUp(title: title, selection: $selection, options: options) { isFocused = $0 }) }.focusVisibleRing(isFocused: isFocused)
    }
}

private struct SystemPopUp<ID: Hashable, Options: View>: View {
    let title: LocalizedStringResource
    @Binding var selection: ID
    let options: Options
    let onFocusChange: (Bool) -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        Picker(title, selection: $selection) { options }.pickerStyle(.menu).labelsHidden().buttonSizing(.flexible).focused($isFocused).onChange(of: isFocused) { onFocusChange(isFocused) }.frame(
            maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct InvisibleHost<Content: View>: NSViewRepresentable {
    let content: Content

    func makeNSView(context: Context) -> Host {
        let view = Host(rootView: HostedContent(content, environment: context.environment))
        view.sizingOptions = []
        view.alphaValue = 0
        return view
    }

    func updateNSView(_ view: Host, context: Context) { view.update(content, environment: context.environment, transaction: context.transaction) }

    final class Host: NSHostingView<HostedContent<Content>> {
        private var popUp: NSPopUpButton? {
            sequence(state: subviews) { waiting in
                waiting.popLast().map { view in
                    waiting.append(contentsOf: view.subviews)
                    return view
                }
            }.firstNonNil { view in view as? NSPopUpButton }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) ?? (frame.contains(point) ? self : nil) }

        override func mouseDown(with event: NSEvent) {
            switch popUp {
            case let popUp?: popUp.performClick(nil)
            case nil: super.mouseDown(with: event)
            }
        }
    }
}
