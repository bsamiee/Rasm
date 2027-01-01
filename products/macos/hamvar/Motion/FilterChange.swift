internal import Encoding
internal import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct FilterChange: Equatable, Sendable {
    private let destination: PointerFilter.Destination
    private let index: Double
    private let curve: ParametricCurve?
    private let endpoints: [Double]

    var change: PointerFilter.Change {
        let rows = curve.map { parameters in endpoints.map { (index: $0, parameters: parameters) } }
        return .init(destination: destination, index: index, curves: rows ?? [])
    }

    init?(_ subject: PointerFilter.Subject, reading: Motion.Reading, settings: PointerSettings) throws(PointerError) {
        let observed = reading.observed
        let pad = reading.isTrackpad
        let tracking = subject == .tracking
        let stops = tracking ? reading.trackingStops : reading.scrollingStops
        let path = pad ? (tracking ? settings.padTracking : settings.padScroll) : (tracking ? settings.tracking : settings.wheel)
        let selected = pad ? (tracking ? settings.padSpeed : settings.padScrollingSpeed) : (tracking ? settings.speed : settings.scrollingSpeed)
        switch (path, selected) {
        case (nil, nil) where pad || !tracking || settings.acceleration == nil: return nil
        default: break
        }
        index = try PointerError.require(selected ?? reading.system[subject]?.index, or: .unresolvedDestination(subject))
        destination = pad ? .trackpad : tracking ? .shared : .mouse
        endpoints = try [PointerError.require(stops.first, or: .unsupportedDomain), PointerError.require(stops.last, or: .unsupportedDomain)]
        switch (subject, path) {
        case (_, .custom) where pad:
            let values = tracking ? settings.padTrackingCurve ?? observed.padTrackingCurve : settings.padScrollCurve ?? observed.padScrollCurve
            curve = try PointerError.require(values, or: .unsupportedDomain).encoded()
        case (.tracking, .custom): curve = try reading.response(settings.trackingCurve ?? observed.trackingCurve, using: reading.trackingCalibration())
        case (.scrolling, .custom) where !settings.postsWheel: curve = try reading.response(settings.wheelCurve ?? observed.wheelCurve, using: reading.scrollCalibration())
        case (.tracking, _) where !pad && (settings.acceleration ?? observed.acceleration) == false:
            switch try reading.pointer(at: index, accelerated: false)?.curve.source {
            case .parametric(let flat): curve = try flat.encoded()
            default: throw .unsupportedDomain
            }
        default: curve = nil
        }
    }

    func confirm(_ update: PointerFilter.Update) throws(PointerError) {
        let result = try update.confirmed
        let address = try PointerError.require(update.fields.first?.address, or: .unresolvedDestination(update.subject))
        let axes: [PointerFilter.Snapshot.Axis] = update.subject == .tracking ? [.vertical] : PointerFilter.Snapshot.Axis.allCases.filter { result.diagnostic(along: $0)?.accelerator != nil }
        try PointerError.require(!axes.isEmpty, .unconfirmed(address))
        _ = try axes.mapCollectingErrors { axis throws(PointerError) in
            let algorithm: PointerFilter.Snapshot.Algorithm
            switch curve {
            case .some: algorithm = .parametric
            case nil:
                let source = try update.subject == .tracking ? result.pointerTransfer(systemIndex: index)?.curve.source : result.wheelTransfer(along: axis, systemIndex: index)?.curve.source
                algorithm =
                    switch source {
                    case .table: .table
                    case .parametric: .parametric
                    case nil: throw PointerError.unconfirmed(address)
                    }
            }
            let match = try result.confirms(algorithm, at: index, along: axis, parameters: curve)
            try PointerError.require(match == true, match == nil ? .unconfirmed(address) : .refused(address))
        }
    }
}
