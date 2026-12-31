public import CoreGraphics
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct EditorMetrics: Hashable, Sendable {
    public static let standard = Self()

    public var richTextMinimumHeight: CGFloat = 140
    public var richTextFloorHeight: CGFloat = 64
    public var commandButtonWidth: CGFloat = 26
    public var commandButtonHeight: CGFloat = 24
    public var textContainerHorizontalInset: CGFloat = 8
    public var textContainerVerticalInset: CGFloat = 8
    public var gutterMinimumWidth: CGFloat = 38
    public var gutterHorizontalPadding: CGFloat = 20
    public var gutterDiffMarkerWidth: CGFloat = 3
    public var gutterBreakpointDiameter: CGFloat = 6
    public var gutterDiagnosticSize: CGFloat = 10
    public var blockquoteBarWidth: CGFloat = 3

    public var textContainerInset: CGSize { CGSize(width: textContainerHorizontalInset, height: textContainerVerticalInset) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var editorMetrics: EditorMetrics = .standard }
