internal import Encoding

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sequence {
    func settled<Value>() throws(RenderingError) -> [Value] where Element == Result<Value, RenderingError> {
        let waits = SubmissionWaits.current
        var values: [Value] = []
        values.reserveCapacity(underestimatedCount)
        var pending: RenderingError?
        try forEach { outcome throws(RenderingError) in
            switch outcome {
            case .success(let value): values.append(value)
            case .failure(let error) where waits?.blocks(error) == true: pending = pending ?? error
            case .failure(let error): throw error
            }
        }
        try pending?.raise()
        return values
    }
}
