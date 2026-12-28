public import Foundation
public import MaterialsLayout
public import Rendering

// --- [ERRORS] --------------------------------------------------------------------------

public struct MaterialRefusal: CustomNSError, Equatable, LocalizedError, Sendable {
    public static let errorDomain = "Materials"

    public let status: material_status
    public let reason: material_refusal
    public let place: String?
    public let message: String
    public let limits: ClosedRange<Double>?

    init(status: material_status, reason: material_refusal = .none, place: String? = nil, message: String, limits: ClosedRange<Double>? = nil) {
        self.status = status
        self.reason = reason
        self.place = place
        self.message = message
        self.limits = limits
    }

    init(_ status: material_status, _ error: material_error?) {
        let place = unsafe error.map { held in unsafe String(cString: held.place) } ?? ""
        let limits = unsafe error.flatMap { held in unsafe held.refusal == .outside ? held.least...max(held.least, held.most) : nil }
        unsafe self.init(
            status: status, reason: error?.refusal ?? .none, place: place.isEmpty ? nil : place, message: error.map { held in unsafe String(cString: held.message) } ?? "", limits: limits)
    }

    public var errorCode: Int { Int(status.rawValue) }
    public var errorDescription: String? { message }
    public var failureReason: String? { place }
}

extension RenderingError {
    public var materialRefusal: MaterialRefusal? {
        switch self {
        case .renderFailed(let failure?), .renderStalled(let failure): (failure as any Error) as? MaterialRefusal
        default: nil
        }
    }
}
