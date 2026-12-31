public import CoreFoundation
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct WorkbenchMetrics: Hashable, Sendable {
    public enum CloseVisibility: String, Codable, Sendable {
        case always
        case engaged
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Header: Hashable, Sendable {
        public var horizontalPadding: CGFloat? = nil
        public var verticalPadding: CGFloat? = nil
        public var itemSpacing: CGFloat? = nil
        public var labelSpacing: CGFloat? = nil
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Tab: Hashable, Sendable {
        public var barPadding: CGFloat? = nil
        public var spacing: CGFloat? = nil
        public var horizontalPadding: CGFloat? = nil
        public var verticalPadding: CGFloat? = nil
        public var contentSpacing: CGFloat? = nil
        public var labelSpacing: CGFloat? = nil
        public var cornerRadius: CGFloat? = nil
        public var closeVisibility: CloseVisibility = .always
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct DropZone: Hashable, Sendable {
        public var edgeFraction: CGFloat = 0.25
        public var previewOpacity: Double? = nil

        var band: CGFloat { edgeFraction.isFinite ? min(max(edgeFraction, 0.05), 0.45) : Self().edgeFraction }

        func opacity(or fallback: Double) -> Double { previewOpacity.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil } ?? fallback }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Divider: Hashable, Sendable {
        public var hitHalo: CGFloat = 3
        public var accessibilityStep: CGFloat = 0.05
        public var resizeDuration: TimeInterval? = nil

        var halo: CGFloat { hitHalo.nonnegativeFinite ?? Self().hitHalo }
        var step: CGFloat { accessibilityStep.isFinite ? min(max(accessibilityStep, 0.01), 0.5) : Self().accessibilityStep }

        func duration(or fallback: TimeInterval) -> TimeInterval { resizeDuration.flatMap(\.nonnegativeFinite) ?? fallback }
    }

    public static let standard = Self()

    public var header: Header = .init()
    public var tab: Tab = .init()
    public var dropZone: DropZone = .init()
    public var divider: Divider = .init()
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGFloat? { func length(or fallback: CGFloat) -> CGFloat { flatMap(\.nonnegativeFinite) ?? fallback } }

extension EnvironmentValues { @Entry public var workbenchMetrics: WorkbenchMetrics = .standard }
