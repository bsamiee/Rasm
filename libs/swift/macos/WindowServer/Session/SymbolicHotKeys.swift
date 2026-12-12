public import Errors
internal import CoreGraphics
internal import PrivateSPI

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum SymbolicHotKeys: Sendable {
    public static func isEnabled(_ hotKeyID: UInt32) -> Bool { if #_hasSymbol(CGSIsSymbolicHotKeyEnabled) { CGSIsSymbolicHotKeyEnabled(hotKeyID) } else { false } }

    public static func setEnabled(_ hotKeyID: UInt32, enabled: Bool) throws(DomainError<WindowServerReason>) {
        let status: CGError = if #_hasSymbol(CGSSetSymbolicHotKeyEnabled) { CGSSetSymbolicHotKeyEnabled(hotKeyID, enabled) } else { .notImplemented }
        try DomainError<WindowServerReason>.check(status, subject: "SLSSetSymbolicHotKeyEnabled(\(hotKeyID))")
    }
}
