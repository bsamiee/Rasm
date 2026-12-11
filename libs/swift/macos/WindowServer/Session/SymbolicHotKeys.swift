public import Errors
internal import CoreGraphics
internal import PrivateSPI.SkyLightProcesses

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum SymbolicHotKeys: Sendable {
    public static func isEnabled(_ hotKeyID: UInt32) -> Bool {
        rasm_sls_symbolic_hotkey_get(hotKeyID)
    }

    public static func setEnabled(_ hotKeyID: UInt32, enabled: Bool) throws(DomainError<WindowServerReason>) {
        let status = CGError(rawValue: rasm_sls_symbolic_hotkey_set(hotKeyID, enabled)) ?? .failure
        guard status == .success else {
            throw DomainError<WindowServerReason>(status, subject: "SLSSetSymbolicHotKeyEnabled(\(hotKeyID))")
        }
    }
}
