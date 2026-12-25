internal import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Binding where Value: Equatable { @MainActor func commit(_ value: Value) { (value != wrappedValue ? self : nil)?.wrappedValue = value } }
