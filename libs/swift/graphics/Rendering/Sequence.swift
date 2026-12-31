internal import Encoding

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sequence {
    func encodeEach<Failure: Error>(_ encode: (Element) throws(Failure) -> Void) throws(Failure) { for element in self { try encode(element) } }

    func folded<Value, Failure: Error>(from start: Value, _ step: (Value, Element) throws(Failure) -> Value) throws(Failure) -> Value {
        var value = start
        try encodeEach { element throws(Failure) in value = try step(value, element) }
        return value
    }

    func settled<Value>() throws(RenderingError) -> [Value] where Element == Result<Value, RenderingError> {
        let failures = compactMap { outcome in
            switch outcome {
            case .failure(let error): error
            case .success: nil
            }
        }
        try (failures.first { error in SubmissionWaits.current?.blocks(error) != true } ?? failures.first)?.raise()
        return try map { outcome throws(RenderingError) in try outcome.get() }
    }
}
