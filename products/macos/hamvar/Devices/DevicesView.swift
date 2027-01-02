internal import Algorithms
internal import Foundation
private import Host
internal import IdentifiedCollections
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct DevicesView: View {
    private static let pages: [Navigation.Page] = [.indicators, .profiles, .windows, .audio, .applications, .input, .keyboards]

    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        let accessories = session.devices.all.filter { !$0.isBuiltIn && $0.kind != .mac }
        let (others, inputs) = accessories.partitioned { $0.isPointing || $0.kind == .keyboard }
        VStack(spacing: spacing.section) {
            GrantAdvisory()
            section([session.devices.mac].compactMap(\.self))
            section(inputs)
            section(others)
            PanelSection { ForEach(Self.pages, id: \.self) { $0.link(in: session) } }
        }
    }

    private func section(_ devices: [Device]) -> some View { devices.isEmpty ? nil : PanelSection { ForEach(devices) { DeviceRow(device: $0) } } }
}
