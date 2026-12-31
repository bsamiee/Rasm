public import CoatLayout

#if HAS_RENDERING
    internal import Rendering
#endif

// --- [VALUES] --------------------------------------------------------------------------

public let limeCoat = studio_coat.lime

// --- [OPERATIONS] ----------------------------------------------------------------------

#if HAS_RENDERING
    public func grainSizeInMillimeters(_ coat: studio_coat = .lime) -> Double? { studio_coat.parameter(\.grain.size)?.shown(Double(coat.grain.size)) }
#endif
