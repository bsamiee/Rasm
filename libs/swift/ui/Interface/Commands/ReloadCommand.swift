public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ReloadCommand: Commands {
    @FocusedValue(\.reload) private var reload

    private let placement: CommandPlacement
    private let shortcut: KeyboardShortcut?

    public init(placement: CommandPlacement = .before(.toolbar), shortcut: KeyboardShortcut? = KeyboardShortcut("r")) { (self.placement, self.shortcut) = (placement, shortcut) }

    public var body: some Commands {
        placement.commands(LocalizedStringResource.reload) { Button(LocalizedStringResource.reload) { reload?.value() }.keyboardShortcut(shortcut).disabled(reload == nil) }
    }
}

private struct ReloadTarget: ViewModifier {
    @Environment(\.refresh) private var refresh

    @State private var run = ActionRun()

    func body(content: Content) -> some View {
        let start: (@MainActor () -> Void)? = run.isRunning ? nil : refresh.map { refresh in { @MainActor in run.start(action: { _ in await refresh() }, onCompletion: { _ in }) } }
        return content.focusedValue(\.reload, start.map(Reference.init)).onDisappear { run.cancel() }
    }
}

extension FocusedValues { @Entry fileprivate var reload: Reference<@MainActor () -> Void>? }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { public func offersReload() -> some View { modifier(ReloadTarget()) } }
