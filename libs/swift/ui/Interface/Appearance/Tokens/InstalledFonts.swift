internal import AppKit
private import CoreText
internal import Foundation
internal import Observation
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class InstalledFonts: Observable, Sendable {
    private struct Listing: Hashable {
        let isFixedPitch: Bool
        let locale: Locale
    }

    private struct Known {
        let set = UUID()
        var pitches: [String: Bool?] = [:]
        var names: [Listing: [String]] = [:]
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

    private func keep(_ change: (inout Known) -> Void, from set: UUID) {
        state.withLock { current in
            var updated = current
            change(&updated)
            current = current.set == set ? updated : current
        }
    }

    func isFixedPitch(_ name: String) -> Bool? {
        let known = known
        return known.pitches[name]
            ?? {
                let pitch = NSFont(name: name, size: 0)?.isFixedPitch
                keep({ $0.pitches[name] = .some(pitch) }, from: known.set)
                return pitch
            }()
    }

    @MainActor func names(for role: Typography.Role, in locale: Locale = .current) -> [String] {
        let (known, listing) = (known, Listing(isFixedPitch: role == .code, locale: locale))
        return known.names[listing]
            ?? {
                let manager = NSFontManager.shared
                let installed = listing.isFixedPitch ? manager.availableFontNames(with: .fixedPitchFontMask) ?? [] : manager.availableFonts
                let names = installed.sorted(using: String.Comparator(options: [.caseInsensitive, .numeric, .widthInsensitive], locale: locale))
                keep({ $0.names[listing] = names }, from: known.set)
                return names
            }()
    }

    private func refresh() { registrar.withMutation(of: self, keyPath: \.known) { state.withLock { known in known = Known() } } }
}
