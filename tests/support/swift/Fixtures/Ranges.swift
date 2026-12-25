// --- [OPERATIONS] ----------------------------------------------------------------------

extension ClosedRange where Bound: BinaryFloatingPoint {
    public var valuesOutside: [Bound] {
        [lowerBound.nextDown, upperBound.nextUp, -.greatestFiniteMagnitude, .greatestFiniteMagnitude, -.infinity, .infinity, .nan].filter { value in !contains(value) }
    }
}

extension ClosedRange where Bound: FixedWidthInteger { public var valuesOutside: [Bound] { Set([lowerBound &- 1, upperBound &+ 1, .min, .max]).filter { value in !contains(value) }.sorted() } }
