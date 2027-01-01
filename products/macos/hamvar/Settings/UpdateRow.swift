private import CoreFoundation
internal import Foundation
internal import Hosting
internal import Interface
private import Logging
internal import Sparkle
internal import SwiftUI
private import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

struct UpdateRow: View {
    @Environment(Session.self) private var session
    @State private var showingNotes = false

    private var presentation: SoftwareUpdate.Presentation { session.updates.presentation }

    var body: some View {
        switch presentation.phase {
        case .idle, .permission: EmptyView()
        case .checking: SettingRow("Checking for updates", symbol: "arrow.triangle.2.circlepath") { cancel }
        case .available, .ready: offer
        case .downloading(let received, let expected):
            SettingRow("Downloading update", symbol: "arrow.down.circle") {
                HStack {
                    ProgressView(value: expected.map { Double(received) / Double($0) }).accessibilityLabel("Download progress")
                    cancel
                }
            }
        case .extracting(let progress): SettingRow("Preparing update", symbol: "shippingbox") { ProgressView(value: progress) }
        case .installing:
            SettingRow("Installing update", symbol: "arrow.down.circle") {
                if presentation.canRetryTermination { Button("Retry Quit", action: presentation.retryTermination) } else { ProgressView().controlSize(.small) }
            }
        case .installed(let relaunched): SettingRow(relaunched ? "Updated and relaunched" : "Update installed", symbol: "checkmark") { done }
        case .notFound(let reason):
            let title: LocalizedStringResource =
                switch presentation.noUpdateReason {
                case .onLatestVersion: "Up to date"
                case .onNewerThanLatestVersion: "Newer than the latest release"
                case .systemIsTooOld: "Update requires a newer macOS"
                case .systemIsTooNew: "Update requires an older macOS"
                case .hardwareDoesNotSupportARM64: "Update requires Apple silicon"
                default: "No update available"
                }
            SettingRow(title, symbol: "info.circle") {
                HStack {
                    if let release = presentation.latestItem { Text(verbatim: release.displayVersionString).monospacedDigit().help("Latest release") }
                    done
                }
            }.help(reason.localizedDescription)
        case .failed(let error):
            let detail = [error.localizedDescription, (error as NSError).localizedRecoverySuggestion].compactMap(\.self).joined(separator: " ")
            SettingRow("Update failed", symbol: "exclamationmark.triangle", attention: true) { done }.help(detail).accessibilityHint(Text(verbatim: detail))
        }
    }

    private var cancel: some View { Button("Cancel", action: presentation.cancel).disabled(!presentation.canCancel) }

    private var done: some View { Button("Done", action: presentation.acknowledge) }

    private var offer: some View {
        let item = presentation.item
        let title = item.map { LocalizedStringResource("\(ProcessInfo.processInfo.processName) \($0.displayVersionString)") } ?? "Update ready"
        let skip: LocalizedStringResource = item?.isMajorUpgrade == true ? "Skip Upgrade" : "Skip Version"
        let options: (install: LocalizedStringResource, dismiss: LocalizedStringResource, skip: LocalizedStringResource) =
            switch (presentation.phase, presentation.state?.stage) {
            case (.ready, _): ("Install and Relaunch", "Install on Quit", "Cancel Installation")
            case (.available, .installing): ("Install and Relaunch", "Install on Quit", item?.isMajorUpgrade == true ? "Cancel and Skip Upgrade" : "Cancel and Skip Version")
            case (.available, .downloaded): ("Install", "Keep for Later", skip)
            default: ("Install", "Later", skip)
            }
        return SettingRow(title, symbol: "arrow.down.circle", attention: item?.isCriticalUpdate == true) {
            HStack {
                Menu {
                    if item != nil { Button("Release Notes") { showingNotes = true } }
                    Button {
                        presentation.choose(.dismiss)
                    } label: {
                        Text(options.dismiss)
                    }
                    Button(role: .destructive) {
                        presentation.choose(.skip)
                    } label: {
                        Text(options.skip)
                    }
                } label: {
                    Image(systemName: "ellipsis").accessibilityLabel("Update options")
                }.menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize()
                if presentation.canInstall {
                    Button {
                        presentation.choose(.install)
                    } label: {
                        Text(options.install)
                    }
                } else if let url = item?.infoURL {
                    Link("More information", destination: url)
                } else {
                    Button("Done") { presentation.choose(.dismiss) }
                }
            }
        }.hoverPopover(isPresented: $showingNotes, maxHeight: .fraction(1)) { if let item { notes(for: item) } }
    }

    // --- [RELEASE NOTES]

    private func notes(for item: SUAppcastItem) -> some View {
        let linked = item.fullReleaseNotesURL ?? item.releaseNotesURL ?? item.infoURL
        return VStack(alignment: .leading) {
            Text("Release notes").fontWeight(.semibold)
            ScrollView {
                switch presentation.releaseNotes {
                case .success(let download)?: Self.notes(from: download)
                case let result:
                    if case .failure(let error) = result { Text(verbatim: error.localizedDescription).foregroundStyle(.secondary) }
                    if let text = item.itemDescription {
                        let type: UTType =
                            switch item.itemDescriptionFormat {
                            case "markdown": .markdown
                            case "plain-text": .plainText
                            default: .html
                            }
                        Self.notes(text, type: type, url: linked)
                    } else if result == nil {
                        if item.releaseNotesURL != nil { ProgressView() } else { Text("No release notes supplied.") }
                    }
                }
            }.fittedScrollHeight()
            if let linked { Link("View release notes", destination: linked) }
        }.textSelection(.enabled)
    }

    private static func notes(from download: SPUDownloadData) -> Text {
        let charset =
            download.textEncodingName.flatMap { name -> String.Encoding? in
                let value = CFStringConvertIANACharSetNameToEncoding(name as CFString)
                return value == kCFStringEncodingInvalidId ? nil : String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(value))
            } ?? .utf8
        let text = String(data: download.data, encoding: charset) ?? String(decoding: download.data, as: UTF8.self)
        let mime = download.mimeType?.lowercased()
        let types = [mime.flatMap { UTType(mimeType: $0) }, UTType(filenameExtension: download.url.pathExtension)].compactMap(\.self)
        let type: UTType =
            switch mime {
            case "text/x-markdown", "text/markdown": .markdown
            default: types.contains(.markdown) ? .markdown : types.contains(.plainText) ? .plainText : .html
            }
        return notes(text, type: type, url: download.url)
    }

    private static func notes(_ text: String, type: UTType, url: URL?) -> Text {
        do {
            switch type {
            case .markdown: return Text(try AttributedString(markdown: text, baseURL: url?.deletingLastPathComponent()))
            case .html:
                let document = try XMLDocument(xmlString: text, options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever])
                let content = try document.nodes(forXPath: "//body/text() | //body/*[not(self::script or self::style)]").compactMap(\.stringValue)
                return Text(verbatim: content.isEmpty ? document.rootElement()?.stringValue ?? text : content.joined(separator: "\n"))
            default: return Text(verbatim: text)
            }
        } catch {
            Logger.current.debug("Could not format release notes", error: error)
            return Text(verbatim: text)
        }
    }
}
