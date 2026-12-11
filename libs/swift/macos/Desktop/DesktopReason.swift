public import Errors

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorReason public enum DesktopReason {
    case graphics(GraphicsStatus)
    case size(expected: Int, read: Int)
}
