internal import CoreFoundation
internal import Foundation
internal import Sparkle
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct UpdateSettings<Notes: View>: View {
    private struct Preference: View {
        let updater: SPUUpdater
        let path: ReferenceWritableKeyPath<SPUUpdater, Bool>
        let title: LocalizedStringResource

        var body: some View { Toggle(isOn: Binding(get: { updater[keyPath: path] }, set: { updater[keyPath: path] = $0 })) { Text(title) } }
    }

    private let presentation: SoftwareUpdate.Presentation
    private let symbols: (updates: String, options: String)
    private let notes: (SoftwareUpdate.ReleaseNotes) -> Notes
    @State private var sharesProfile = false

    public init(
        _ presentation: SoftwareUpdate.Presentation, symbols: (updates: String, options: String) = ("arrow.triangle.2.circlepath", "ellipsis"),
        @ViewBuilder notes: @escaping (SoftwareUpdate.ReleaseNotes) -> Notes
    ) {
        self.symbols = symbols
        (self.presentation, self.notes) = (presentation, notes)
    }

    public var body: some View {
        presentation.updater.map { updater in
            Group {
                LabeledContent {
                    Button {
                        updater.checkForUpdates()
                    } label: {
                        Text("Check Now", bundle: .module)
                    }.disabled(!updater.canCheckForUpdates)
                } label: {
                    Label {
                        Text("Software updates", bundle: .module)
                    } icon: {
                        Image(systemName: symbols.updates)
                    }
                    updater.lastUpdateCheckDate.map { date in Text("Last checked \(date, format: .relative(presentation: .named))", bundle: .module).foregroundStyle(.secondary) }
                }
                Preference(updater: updater, path: \.automaticallyChecksForUpdates, title: .init("Check automatically", bundle: .module))
                if updater.automaticallyChecksForUpdates {
                    LabeledContent {
                        TextField(
                            value: Binding(
                                get: { Measurement(value: updater.updateCheckInterval, unit: UnitDuration.seconds).converted(to: .hours).value },
                                set: { hours in
                                    updater.updateCheckInterval =
                                        hours.isFinite && hours > 0 ? Measurement(value: hours, unit: UnitDuration.hours).converted(to: .seconds).value : updater.updateCheckInterval
                                }), format: .number
                        ) { Text("Hours", bundle: .module) }.multilineTextAlignment(.trailing).fixedSize()
                    } label: {
                        Text("Hours between checks", bundle: .module)
                    }
                    if updater.allowsAutomaticUpdates { Preference(updater: updater, path: \.automaticallyDownloadsUpdates, title: .init("Download updates in the background", bundle: .module)) }
                    Preference(updater: updater, path: \.sendsSystemProfile, title: .init("Share system information with update checks", bundle: .module))
                }
            }
        }
        switch presentation.phase {
        case .idle: EmptyView()
        case .unconfigured: Text("This build has no update feed.", bundle: .module)
        case .replaced(let reopen):
            LabeledContent {
                Button(action: reopen) { Text("Reopen", bundle: .module) }
            } label: {
                Text("Reopen the app to use the new version.", bundle: .module)
            }
        case .permission(_, let respond):
            VStack(alignment: .leading) {
                Text("Check for updates automatically?", bundle: .module)
                Toggle(isOn: $sharesProfile) { Text("Share system information with update checks", bundle: .module) }
                HStack {
                    Button {
                        respond(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: sharesProfile))
                    } label: {
                        Text("Check Automatically", bundle: .module)
                    }
                    Button {
                        respond(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false))
                    } label: {
                        Text("Check Manually", bundle: .module)
                    }
                }
            }
        case .checking(let cancel):
            LabeledContent {
                cancelButton(cancel)
            } label: {
                Text("Checking for updates", bundle: .module)
            }
        case .available(let offer): update(offer)
        case .downloading(let download):
            HStack {
                ProgressView(value: download.fraction) { Text("Downloading update", bundle: .module) }
                download.cancel.map(cancelButton)
            }
        case .extracting(let progress): ProgressView(value: progress) { Text("Preparing update", bundle: .module) }
        case .installing(let retry):
            LabeledContent {
                ProgressView().controlSize(.small)
                retry.map { action in Button(action: action) { Text("Retry Quit", bundle: .module) } }
            } label: {
                Text("Installing update", bundle: .module)
            }
        case .installed(let relaunched, let done):
            LabeledContent {
                doneButton(done)
            } label: {
                relaunched ? Text("Updated and relaunched", bundle: .module) : Text("Update installed", bundle: .module)
            }
        case .notFound(let reason, let done):
            LabeledContent {
                doneButton(done)
            } label: {
                Text(reason.title)
                reason.latest.map { release in Text(verbatim: release.displayVersionString).monospacedDigit().help(Text("Latest release", bundle: .module)) }
            }
        case .failed(let failure, let done):
            LabeledContent {
                doneButton(done)
            } label: {
                Text("Update failed", bundle: .module)
                Text(failure.advice).foregroundStyle(.secondary)
            }
        }
    }

    private func cancelButton(_ action: @escaping @MainActor () -> Void) -> some View { Button(action: action) { Text("Cancel", bundle: .module) } }
    private func doneButton(_ action: @escaping @MainActor () -> Void) -> some View { Button(action: action) { Text("Done", bundle: .module) } }

    private func update(_ offer: SoftwareUpdate.Presentation.Offer) -> some View {
        let name = presentation.updater?.hostBundle.object(forInfoDictionaryKey: kCFBundleNameKey as String) as? String ?? AppIdentity.displayName
        return DisclosureGroup {
            offer.release.map { release in
                let item = release.item
                return VStack(alignment: .leading) {
                    switch release.notes {
                    case .success(let content)?: notes(content)
                    case .failure?: Text("Release notes could not be downloaded.", bundle: .module)
                    case nil where item.releaseNotesURL == nil: Text("No release notes supplied.", bundle: .module)
                    case nil: ProgressView().controlSize(.small)
                    }
                    (item.fullReleaseNotesURL ?? item.releaseNotesURL ?? item.infoURL).map { url in Link(destination: url) { Text("View release notes", bundle: .module) } }
                }.textSelection(.enabled)
            }
        } label: {
            LabeledContent {
                Menu {
                    Button(action: offer.deferUpdate) { Text(offer.later) }
                    Button(role: .destructive, action: offer.skipUpdate) { Text(offer.skip) }
                } label: {
                    Image(systemName: symbols.options).accessibilityLabel(Text("Update options", bundle: .module))
                }
                switch offer.primary {
                case .install(let title, let install): Button(action: install) { Text(title) }
                case .information(let url): Link(destination: url) { Text("More information", bundle: .module) }
                case .dismiss: doneButton(offer.deferUpdate)
                }
            } label: {
                switch offer.release?.item {
                case let item?:
                    Text("\(name) \(item.displayVersionString)", bundle: .module)
                    if item.isCriticalUpdate { Text("Critical update", bundle: .module).foregroundStyle(.secondary) }
                case nil: Text("Update ready", bundle: .module)
                }
            }
        }
    }
}
