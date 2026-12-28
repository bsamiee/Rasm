internal import Darwin
internal import MemberwiseInit
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public enum CameraMovement: Equatable, Sendable {
    public enum Pivot: Equatable, Sendable {
        case target
        case pointer
    }

    case orbit(around: Pivot)
    case look
    case pan
    case dolly
}

@MemberwiseInit(.public) public struct ModelNavigation: Equatable, Sendable {
    public static let none = Self(drag: nil, shiftedDrag: nil, optionDrag: nil, secondaryDrag: nil, wheelDrag: nil, scroll: nil, wheel: nil, pinch: false, smartZoom: false, keyboard: false)

    public var drag: CameraMovement? = .orbit(around: .target)
    public var shiftedDrag: CameraMovement? = .pan
    public var optionDrag: CameraMovement? = .look
    public var secondaryDrag: CameraMovement? = .pan
    public var wheelDrag: CameraMovement? = .pan
    public var scroll: CameraMovement? = .pan
    public var wheel: CameraMovement? = .dolly
    public var pinch: Bool = true
    public var smartZoom: Bool = true
    public var keyboard: Bool = true
    public var vertical: SIMD3<Double> = SIMD3(0, 0, 1)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CameraPose {
    public func moved(_ movement: CameraMovement, by offset: SIMD2<Double>, vertical: SIMD3<Double> = SIMD3(0, 0, 1), toward point: SIMD3<Double>? = nil) -> Self {
        switch movement {
        case .orbit(around: .target): orbited(by: offset * .pi, vertical: vertical)
        case .orbit(around: .pointer): orbited(by: offset * .pi, around: point, vertical: vertical)
        case .look where !lens.isParallel: looked(by: offset * lens.height, vertical: vertical)
        case .look, .pan: panned(by: offset, holding: point)
        case .dolly: dollied(by: exp2(-2 * offset.y), toward: point)
        }
    }
}
