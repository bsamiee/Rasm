internal import AppKit
private import CoreText
internal import Foundation
internal import Observation
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class InstalledFonts: NSObject, Observable, Sendable {
    static let shared = InstalledFonts()

    private let registrar = ObservationRegistrar()
    private let pitches = Mutex<[String: Bool?]>([:])

    private override init() {
        super.init()
        [NotificationCenter.default, DistributedNotificationCenter.default()].forEach { center in
            center.addObserver(self, selector: #selector(refresh), name: Notification.Name(kCTFontManagerRegisteredFontsChangedNotification as String), object: nil)
        }
    }

    private var known: [String: Bool?] {
        registrar.access(self, keyPath: \.known)
        return pitches.withLock(\.self)
    }

    func isFixedPitch(_ name: String) -> Bool? {
        known[name]
            ?? {
                let pitch = NSFont(name: name, size: 0)?.isFixedPitch
                pitches.withLock { pitches in pitches[name] = .some(pitch) }
                return pitch
            }()
    }

    @MainActor func names(for role: Typography.Role) -> [String] {
        registrar.access(self, keyPath: \.known)
        let manager = NSFontManager.shared
        let names = role == .code ? manager.availableFontNames(with: .fixedPitchFontMask) ?? [] : manager.availableFonts
        return names.sorted(using: .localizedStandard)
    }

    @objc private func refresh() { registrar.withMutation(of: self, keyPath: \.known) { pitches.withLock { pitches in pitches = [:] } } }
}
