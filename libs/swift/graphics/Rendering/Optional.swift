@unsafe @preconcurrency internal import Metal

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Optional {
    func value<Failure: Error>(orMaking make: () throws(Failure) -> Wrapped) throws(Failure) -> Wrapped {
        switch self {
        case let value?: value
        case nil: try make()
        }
    }

    func bindings(_ path: (Wrapped) -> [any MTLBinding]) throws(RenderingError) -> [any MTLBinding] {
        switch self {
        case let reflection?: path(reflection)
        case nil: throw .unmet(.bindingReflection)
        }
    }
}
