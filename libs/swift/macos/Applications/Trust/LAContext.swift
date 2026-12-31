public import LocalAuthentication

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LAContext {
    public static var nonInteractive: LAContext {
        let context = LAContext()
        context.interactionNotAllowed = true
        return context
    }
}
