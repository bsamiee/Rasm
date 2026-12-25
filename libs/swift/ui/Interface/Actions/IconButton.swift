internal import Foundation
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct IconButton: View {
    private let title: Text
    private let systemImage: String
    private let role: ButtonRole?
    private let action: () -> Void

    init(_ title: Text, systemImage: String, role: ButtonRole? = nil, action: @escaping () -> Void) { (self.title, self.systemImage, self.role, self.action) = (title, systemImage, role, action) }

    init(_ title: LocalizedStringResource, systemImage: String, role: ButtonRole? = nil, action: @escaping () -> Void) { self.init(Text(title), systemImage: systemImage, role: role, action: action) }

    var body: some View { Button(role: role, action: action) { ActionIconLabel(systemImage: systemImage, title: title) }.buttonStyle(.plain).help(title) }
}
