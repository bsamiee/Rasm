// --- [OPERATIONS] ----------------------------------------------------------------------

extension Result {
    package var success: Success? {
        switch self {
        case .success(let value): value
        case .failure: nil
        }
    }

    package var failure: Failure? {
        switch self {
        case .success: nil
        case .failure(let error): error
        }
    }
}
