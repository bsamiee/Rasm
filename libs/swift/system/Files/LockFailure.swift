// --- [TYPES] ---------------------------------------------------------------------------

package protocol LockFailure: Error {
    static func lock(_ failure: FileFailure) -> Self
    static var cancelled: Self { get }
    func releasing(_ release: Result<Void, Self>) -> Self
}
