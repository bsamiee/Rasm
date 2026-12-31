internal import AppKit

// --- [TYPES] ---------------------------------------------------------------------------

struct StatusItemPress: Equatable {
    enum Kind { case primary, context }

    let kind: Kind
    let point: CGPoint

    @MainActor init?(_ event: NSEvent?) {
        switch event {
        case let event? where [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type):
            let isPrimary = event.type == .leftMouseDown && (!event.modifierFlags.contains(.control) || event.modifierFlags.contains(.command))
            (kind, point) = (isPrimary ? .primary : .context, event.screenLocation)
        case .some, nil: return nil
        }
    }
}

enum SessionAnswer: Equatable {
    case open
    case close
    case contextMenu
    case keep

    init(isPresented: Bool, sinceChange elapsed: Duration?, pressLength: Duration, opensContextMenu: Bool = false) {
        self =
            switch (opensContextMenu, isPresented, elapsed) {
            case (true, _, _): .contextMenu
            case (false, _, let elapsed?) where elapsed < pressLength: .keep
            case (false, true, _): .close
            case (false, false, _): .open
            }
    }
}
