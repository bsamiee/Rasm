package import Errors

// --- [ERRORS] --------------------------------------------------------------------------

package struct DesktopError: ModuleError, Equatable {
    @ErrorReason
    package enum Reason {
        case graphics(GraphicsStatus)
        case size(expected: Int, read: Int)
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }
}
