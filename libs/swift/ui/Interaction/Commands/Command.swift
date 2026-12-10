public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct Command<ID: Hashable & Sendable>: Identifiable, Sendable {
    // --- [DEFINITION]

    public let id: ID
    public let title: String
    public let subtitle: String?
    public let systemImage: String?
    public let keywords: [String]
    public let role: ButtonRole?
    public let shortcut: KeyboardShortcut?
    public let physicalShortcut: PhysicalShortcut?
    public let isEnabled: Bool
    private let action: @MainActor @Sendable () -> Void

    public init(
        id: ID,
        title: String,
        subtitle: String? = nil,
        systemImage: String? = nil,
        keywords: [String] = [],
        role: ButtonRole? = nil,
        shortcut: KeyboardShortcut? = nil,
        physicalShortcut: PhysicalShortcut? = nil,
        isEnabled: Bool = true,
        action: @escaping @MainActor @Sendable () -> Void,
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.keywords = keywords
        self.role = role
        self.shortcut = shortcut
        self.physicalShortcut = physicalShortcut
        self.isEnabled = isEnabled
        self.action = action
    }

    // --- [EXECUTION]

    @MainActor
    @discardableResult
    public func perform() -> Bool {
        guard isEnabled else { return false }
        action()
        return true
    }
}
