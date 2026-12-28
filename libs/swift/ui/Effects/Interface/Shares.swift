internal import CoreGraphics
internal import Rendering
internal import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGFloat {
    internal var unitShare: Float { Float(min(max(0, self), 1)) }
    internal var nonnegative: Float { Float(max(0, self)) }
}

extension [Image?] {
    internal var shared: (picture: FieldPicture?, refusal: InlinePass.Requirement?) {
        let shown = compactMap(\.self)
        return (shown.first.map(FieldPicture.image), shown.allSatisfy { image in image == shown.first } ? nil : .distinctImages)
    }
}
