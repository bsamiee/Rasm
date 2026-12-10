public import AppKit
public import SwiftUI

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class HostedScenes<Content: Scene> {
    public let representation: NSHostingSceneRepresentation<Content>
    public private(set) var isInstalled = false

    public var environment: EnvironmentValues {
        representation.environment
    }

    public init(@SceneBuilder rootScene: () -> Content) {
        self.representation = NSHostingSceneRepresentation(rootScene: rootScene)
    }

    public func install(into application: NSApplication = .shared) {
        guard !isInstalled else { return }
        application.addSceneRepresentation(representation)
        isInstalled = true
    }
}
