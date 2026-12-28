public import Foundation
public import MaterialsLayout
public import Rendering

// --- [ERRORS] --------------------------------------------------------------------------

public struct MaterialRefusal: CustomNSError, Equatable, LocalizedError, Sendable {
    public static let errorDomain = "Materials"

    public let status: material_status
    public let place: String?
    public let message: String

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
