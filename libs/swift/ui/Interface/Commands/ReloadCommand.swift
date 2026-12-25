public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct ReloadTarget: ViewModifier {
    @Environment(\.refresh) private var refresh
    @State private var isReloading = false

    func body(content: Content) -> some View {
        let start: (@MainActor () -> Void)? = isReloading ? nil : refresh.map { refresh in { @MainActor in reload(refresh) } }
        return content.focusedValue(\.reload, start)
    }

    private func reload(_ refresh: RefreshAction) {
        isReloading = true
        Task {
            await refresh()
            isReloading = false
        }
    }
}

public struct ReloadCommand: Commands {
    @FocusedValue(\.reload) private var reload

    public init() {}

    public var body: some Commands { CommandGroup(before: .toolbar) { Button(LocalizedStringResource.reload) { reload?() }.keyboardShortcut("r").disabled(reload == nil) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FocusedValues {
    private struct ReloadKey<Value>: FocusedValueKey {}

    var reload: (@MainActor () -> Void)? {
        get { self[ReloadKey<@MainActor () -> Void>.self] }
        set { self[ReloadKey<@MainActor () -> Void>.self] = newValue }
    }
}

extension View { public func offersReload() -> some View { modifier(ReloadTarget()) } }
