private import AsyncAlgorithms
private import Concurrency
private import Foundation
internal import Hosting
internal import Observation
internal import Sparkle

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class Updates {
    private let store: SettingsStore
    let presentation = SoftwareUpdate.Presentation()
    var panelVisible = true

    init(store: SettingsStore) { self.store = store }

    private var automation: SPUUpdater.Automation { store.preferences.app.checksForUpdates ? .check : .off }

    var service: SoftwareUpdate { SoftwareUpdate(configuration: .automatic, userDriver: { [presentation] _, _ in presentation }, configure: { [self] updater in updater.automation = automation }) }

    private func needsReply(_ access: Access) -> Bool {
        switch presentation.phase {
        case .permission: true
        case .available, .ready:
            !panelVisible && !access.isRequesting && automation != .off && store.preferences.app.installsUpdates && presentation.state?.userInitiated == false && presentation.canInstall
        default: false
        }
    }

    func run(in session: Session) async {
        presentation.onFocus = { [weak session] in
            session?.navigation.show(.settings)
            session?.navigation.open()
        }
        defer { presentation.onFocus = {} }
        let changes = Observations { [self] in (automation, presentation.updater != nil, pending: needsReply(session.access)) }
        await changes.removeDuplicates { previous, next in !next.pending && previous == next }.forEach { policy, _, reply in
            switch presentation.updater {
            case let updater? where updater.automation != policy: updater.automation = policy
            default: break
            }
            switch presentation.phase {
            case .permission: presentation.respond(.init(automaticUpdateChecks: policy != .off, automaticUpdateDownloading: false, sendSystemProfile: false))
            case _ where reply && needsReply(session.access): presentation.choose(.install)
            default: break
            }
        }
    }
}
