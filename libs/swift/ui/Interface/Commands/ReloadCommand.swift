public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ReloadCommand: Commands {
    @FocusedValue(\.reload) private var reload

    public init() {}

    public var body: some Commands { CommandGroup(before: .toolbar) { Button(LocalizedStringResource.reload) { reload?() }.keyboardShortcut("r").disabled(reload == nil) } }
}

private struct ReloadTarget: ViewModifier {
    @Environment(\.refresh) private var refresh

    @State private var run = ActionRun()

    func body(content: Content) -> some View {
        let start: (@MainActor () -> Void)? = run.isRunning ? nil : refresh.map { refresh in { @MainActor in run.start(action: { _ in await refresh() }, onCompletion: { _ in }) } }
        return content.focusedValue(\.reload, start).onDisappear { run.cancel() }
    }
}

extension FocusedValues {
    private struct ReloadKey<Value>: FocusedValueKey {}

    var reload: (@MainActor () -> Void)? {
        get { self[ReloadKey<@MainActor () -> Void>.self] }
        set { self[ReloadKey<@MainActor () -> Void>.self] = newValue }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { public func offersReload() -> some View { modifier(ReloadTarget()) } }
