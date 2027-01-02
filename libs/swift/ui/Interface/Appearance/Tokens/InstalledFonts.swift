internal import AppKit
private import Containers
private import CoreText
internal import Foundation
internal import Observation
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class InstalledFonts: Observable, Sendable {
    private final class Known: Sendable {
        let pitches = Mutex(BoundedCache<String, Bool?>(capacity: Typography.Role.allCases.count))
        @MainActor var names: [Bool: (locale: Locale, sorted: [String])] = [:]
    }

    static let shared = InstalledFonts()

    private let registrar = ObservationRegistrar()
    private let state = Mutex(Known())

    private init() {
        let changed = Notification.Name(kCTFontManagerRegisteredFontsChangedNotification as String)
        [NotificationCenter.default, DistributedNotificationCenter.default()].forEach { center in center.addObserver(forName: changed, object: nil, queue: nil) { _ in InstalledFonts.shared.refresh() }
        }
    }

    private var known: Known {
        registrar.access(self, keyPath: \.known)
        return state.withLock(\.self)
    }

    func isFixedPitch(_ name: String) -> Bool? { known.pitches.value(forKey: name) { NSFont(name: name, size: 0)?.isFixedPitch } }

    @MainActor func names(for role: Typography.Role, in locale: Locale) -> [String] {
        let (fonts, fixed) = (known, role == .code)
        func load() -> [String] {
            let manager = NSFontManager.shared
            let installed = fixed ? manager.availableFontNames(with: .fixedPitchFontMask) ?? [] : manager.availableFonts
            let sorted = installed.sorted(using: String.Comparator(options: [.caseInsensitive, .numeric, .widthInsensitive], locale: locale))
            fonts.names[fixed] = (locale, sorted)
            return sorted
        }
        return fonts.names[fixed].flatMap { $0.locale == locale ? $0.sorted : nil } ?? load()
    }

    private func refresh() { registrar.withMutation(of: self, keyPath: \.known) { state.withLock { known in known = Known() } } }
}
