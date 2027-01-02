// --- [OPERATIONS] ----------------------------------------------------------------------

extension Result {
    public var success: Success? {
        switch self {
        case .success(let value): value
        case .failure: nil
        }
    }

    public var failure: Failure? {
        switch self {
        case .success: nil
        case .failure(let error): error
        }
    }
}
