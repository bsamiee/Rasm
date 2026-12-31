internal import AppKit
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private final class FindResponder: NSObject {
    var perform: (@MainActor () -> Void)?

    @objc @MainActor func performTextFinderAction(_: Any?) { perform?() }
}

private struct FindCommand: ViewModifier {
    let perform: (@MainActor () -> Void)?

    @State private var responder = FindResponder()

    func body(content: Content) -> some View {
        content.onKeyPress("f", phases: .down) { press in
            let find = press.heldModifiers == .command ? perform : nil
            find?()
            return find == nil ? .ignored : .handled
        }.supplementalCommandTarget { [responder, perform] action, sender in
            let isFind = action == #selector(FindResponder.performTextFinderAction(_:)) && (sender as? any NSValidatedUserInterfaceItem)?.tag == NSTextFinder.Action.showFindInterface.rawValue
            responder.perform = perform
            return isFind && perform != nil ? responder : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { func onFindCommand(perform: (@MainActor () -> Void)?) -> some View { modifier(FindCommand(perform: perform)) } }
