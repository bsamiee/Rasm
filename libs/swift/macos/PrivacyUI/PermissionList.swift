internal import Concurrency
public import Foundation
public import Interface
internal import MemberwiseInit
public import Privacy
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PermissionList: View {
    @MemberwiseInit(.public) public struct Item: Identifiable, Sendable {
        @Init(label: "_") public let permission: Permission
        @Init(default: nil) public let title: LocalizedStringResource?
        @Init(default: nil) public let reason: LocalizedStringResource?
        public let symbol: SymbolSource

        public var id: Permission { permission }
    }

    @Init(.public, label: "_") private let items: [Item]
    @Init(.public, default: false) private let forResponsibleProcess: Bool

    public var body: some View { ForEach(items) { item in PermissionRow(item: item, forResponsibleProcess: forResponsibleProcess) } }
}

enum PermissionAccess: Hashable {
    case held
    case gained
    case unasked
    case asking
    case refused
    case restricted

    static func next(after earlier: Self?, _ status: Permission.Status) -> Self {
        switch (status, earlier) {
        case (.granted, nil), (.granted, .held?): .held
        case (.granted, _?): .gained
        case (.notDetermined, .asking?): .asking
        case (.notDetermined, .refused?), (.denied, _): .refused
        case (.notDetermined, _): .unasked
        case (.restricted, _): .restricted
        }
    }

    static func settled(_ status: Permission.Status) -> Self { status == .notDetermined ? .refused : next(after: .asking, status) }
}

private struct PermissionRow: View {
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.openURL) private var openURL
    @Environment(\.theme) private var theme

    @State private var access: PermissionAccess?
    @State private var celebrates = false

    let item: PermissionList.Item
    let forResponsibleProcess: Bool

    var body: some View {
        LabeledContent {
            control
        } label: {
            Label {
                Text(item.title ?? item.permission.title)
                item.reason.map { reason in Text(reason).foregroundStyle(theme.colors.secondary) }
            } icon: {
                Glyph(item.symbol)
            }
        }.task(id: appearsActive) { await follow() }
    }

    @ContentBuilder private var control: some View {
        switch access {
        case nil: EmptyView()
        case .held?, .gained?:
            Label(LocalizedStringResource("Allowed", bundle: .module), systemImage: "checkmark.circle.fill").foregroundStyle(theme.colors.success).symbolEffect(.bounce, value: celebrates).onAppear {
                celebrates = access == .gained && motionPolicy.permitsMotion
            }
        case .unasked? where item.permission.isRequestable, .asking?:
            Button(LocalizedStringResource("Request Access", bundle: .module)) { Task { await ask() } }.opacity(access == .asking ? 0 : 1).disabled(access == .asking).overlay {
                access == .asking ? ProgressView().controlSize(.small) : nil
            }
        case .unasked?, .refused?: Button(LocalizedStringResource("Open System Settings", bundle: .module)) { openURL(item.permission.settingsURL) }
        case .restricted?: Text(LocalizedStringResource("Managed by a profile", bundle: .module)).foregroundStyle(theme.colors.secondary)
        }
    }

    private func ask() async {
        access = .asking
        await Permission.request([item.permission], forResponsibleProcess: forResponsibleProcess)
        access = .settled(await Self.status(of: item.permission))
    }

    private func follow() async {
        settle(await Self.status(of: item.permission))
        switch Result(catching: { () throws(PrivacyError) in try Permission.changes(of: [item.permission]) }) {
        case .success(let changes): await changes.forEach { statuses in statuses[item.permission].map(settle) }
        case .failure: ()
        }
    }

    private func settle(_ status: Permission.Status) { access = .next(after: access, status) }

    @concurrent private nonisolated static func status(of permission: Permission) async -> Permission.Status { permission.status() }
}
