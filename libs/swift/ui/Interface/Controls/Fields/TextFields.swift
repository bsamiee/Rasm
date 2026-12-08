import AppKit
public import Foundation
import Observation
public import SwiftUI
import Windowing

// --- [MODELS] --------------------------------------------------------------------------

public enum FieldValidation: Sendable {
    case valid(Text)
    case invalid(Text)
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable private final class SecureFieldReveal {
    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var observers: [NotificationCenter.ObservationToken] = []
    private(set) var isRevealed = false

    var ownsKeyboard: Bool { window?.isKeyWindow == true && NSApplication.shared.isActive }

    func attach(to window: NSWindow?) {
        remask()
        self.window = window
    }

    func reveal() -> Bool {
        guard let window, ownsKeyboard else { return false }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(of: window, for: .didResignKey) { [weak self] _ in self?.remask() },
            center.addObserver(of: NSApplication.shared, for: .willResignActive) { [weak self] _ in self?.remask() },
        ]
        isRevealed = true
        return true
    }

    func remask() {
        isRevealed = false
        observers.removeAll()
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FieldFrame<Content: View>: View {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.interfaceTheme) private var theme

    private let validation: FieldValidation?
    private let focused: Bool
    private let content: Content

    public init(
        validation: FieldValidation? = nil,
        focused: Bool = false,
        @ViewBuilder content: () -> Content,
    ) {
        self.validation = validation
        self.focused = focused
        self.content = content()
    }

    public var body: some View {
        let highlighted = focused && isEnabled && appearsActive
        let shape = RoundedRectangle(cornerRadius: theme.metrics.cornerRadius ?? 8)
        let destructive = theme.colors[.destructive]
        let border: AnyShapeStyle =
            switch (validation, highlighted) {
                case (.invalid, _): AnyShapeStyle(destructive)
                case (_, true): AnyShapeStyle(.tint)
                default: AnyShapeStyle(theme.colors.border)
            }
        VStack(alignment: .leading, spacing: 4) {
            content
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.background, in: shape)
                .overlay {
                    shape.strokeBorder(border, lineWidth: (highlighted ? 2 : 1) * pixelLength)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            switch validation {
                case .valid(let caption):
                    caption.font(.caption).foregroundStyle(.secondary)
                case .invalid(let caption):
                    Label {
                        caption
                    } icon: {
                        Image(systemName: "exclamationmark.circle")
                    }
                    .font(.caption)
                    .foregroundStyle(destructive)
                case nil:
                    EmptyView()
            }
        }
    }
}

public struct RevealableSecureField: View {
    // --- [INPUT]

    private enum Input: Hashable {
        case masked
        case revealed
    }

    @FocusState private var focus: Input?
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive
    @State private var reveal = SecureFieldReveal()
    @Binding private var value: String
    private let title: LocalizedStringResource
    private let prompt: Text?
    private let validation: FieldValidation?
    private let onCopy: (@MainActor (String) -> Void)?

    public init(
        _ title: LocalizedStringResource,
        text: Binding<String>,
        prompt: Text? = nil,
        validation: FieldValidation? = nil,
        onCopy: (@MainActor (String) -> Void)? = nil,
    ) {
        _value = text
        self.title = title
        self.prompt = prompt
        self.validation = validation
        self.onCopy = onCopy
    }

    // --- [PRESENTATION]

    public var body: some View {
        let revealed = isEnabled && reveal.isRevealed && reveal.ownsKeyboard
        let displayed: Input = revealed ? .revealed : .masked
        return FieldFrame(validation: validation, focused: focus == displayed) {
            HStack {
                Group {
                    switch displayed {
                        case .masked:
                            SecureField(title, text: $value, prompt: prompt)
                                .focused($focus, equals: .masked)
                        case .revealed:
                            TextField(title, text: $value, prompt: prompt)
                                .focused($focus, equals: .revealed)
                    }
                }
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .writingToolsBehavior(.disabled)
                .transaction(value: displayed) { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }

                Button {
                    if revealed {
                        reveal.remask()
                    } else if !reveal.reveal() {
                        return
                    }
                    if focus == displayed { focus = revealed ? .masked : .revealed }
                } label: {
                    Label {
                        Text(revealed ? "Hide value" : "Show value", bundle: .module)
                    } icon: {
                        Image(systemName: revealed ? "eye.slash" : "eye")
                            .contentTransition(appearsActive ? .symbolEffect(.replace) : .identity)
                            .motionAnimation(.smooth, value: revealed)
                    }
                    .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)

                if let onCopy {
                    Button {
                        onCopy(value)
                    } label: {
                        Label {
                            Text("Copy value", bundle: .module)
                        } icon: {
                            Image(systemName: "document.on.document")
                        }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(value.isEmpty)
                }
            }
        }
        .onContainingWindowChange(onDetach: { reveal.attach(to: nil) }, reveal.attach(to:))
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { reveal.remask() }
        }
        .onChange(of: displayed) { _, displayed in
            if displayed == .masked, focus == .revealed { focus = nil }
        }
        .onDisappear(perform: reveal.remask)
    }
}
