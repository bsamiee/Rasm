internal import CoreGraphics
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct HiddenWindow: Codable, Equatable, Sendable {
    let id: CGWindowID
    let pid: pid_t
    let alpha: Float

    var restoration: [WindowTransactionOperation] { [.transform(id, .identity), .alpha(id, alpha)] }

    static func standing(_ windows: [Self], ownedBy owner: (CGWindowID) -> pid_t?) -> [Self] { windows.filter { window in owner(window.id) == window.pid } }
}
