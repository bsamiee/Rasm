public import CoreGraphics
public import Desktop
internal import MemberwiseInit
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct CanvasFit: Equatable, Sendable {
    public var margin: CGFloat = 0
    public var maximumScale: CGFloat = 1
    public var followsContent: Bool = true
}

public enum CanvasLimits: Equatable, Sendable {
    case content
    case bounds(CGRect)
    case unlimited
}

@MemberwiseInit(.public) public struct CanvasExtent: Equatable, Sendable {
    public var content: CGRect? = nil
    public var limits: CanvasLimits = .content
    public var fit: CanvasFit = CanvasFit()
    public var rubberBand: RubberBand? = nil

    var region: CGRect? {
        switch limits {
        case .content: content
        case .bounds(let region): region
        case .unlimited: nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry var canvasExtent = CanvasExtent() }
