internal import Applications
private import Color
internal import Foundation
internal import Host
internal import Hosting
private import Interface
private import ServiceManagement
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct DeviceApp: Hashable, Sendable {
    static let options = Self("Logi Options+", .mouse, ["com.logi.optionsplus", "com.logi.cp-dev-mgr", "com.logi.pluginservice"])
    static let karabiner = Self("Karabiner-Elements", .keyboard, ["org.pqrs.Karabiner-Elements.Settings", "org.pqrs.Karabiner-VirtualHIDDevice-Daemon", "org.pqrs.Karabiner-Core-Service"])

    static let all: [Self] = [
        options, Self("Logitech Options", .mouse, ["com.logitech.Logi-Options", "com.logitech.manager.daemon"]), Self("Logitech G HUB", .mouse, ["com.logi.ghub", "com.logi.ghub.agent"]),
        Self("BetterMouse", .mouse, ["com.naotanhaocan.BetterMouse"]), Self("LinearMouse", .mouse, ["com.lujjjh.LinearMouse"]),
        Self("Mac Mouse Fix", .mouse, ["com.nuebling.mac-mouse-fix", "com.nuebling.mac-mouse-fix.helper"]), Self("Mos", .mouse, ["com.caldis.Mos"]),
        Self("SteerMouse", .mouse, ["jp.plentycom.app.SteerMouse", "jp.plentycom.boa.SteerMouse"]), Self("CursorSense", .mouse, ["jp.plentycom.CursorSense.app", "jp.plentycom.CursorSense.boa"]),
        Self("USB Overdrive", .mouse, ["com.usboverdrive.app", "com.usboverdrive.helper"]), Self("Scroll Reverser", .mouse, ["com.pilotmoon.scroll-reverser"]),
        Self("UnnaturalScrollWheels", .mouse, ["com.theron.UnnaturalScrollWheels"]), Self("SmoothScroll", .mouse, ["com.galambalazs.SmoothScroll"]), Self("Smooze Pro", .mouse, ["co.smoozepro.macos"]),
        Self("BetterTouchTool", .trackpad, ["com.hegenberg.BetterTouchTool"]), Self("thePadToo", .trackpad, ["com.naotanhaocan.thePadToo"]), Self("Swish", .trackpad, ["co.highlyopinionated.swish"]),
        Self("Multitouch", .trackpad, ["com.brassmonkery.Multitouch"]), Self("Jitouch", .trackpad, ["com.jitouch.Jitouch"]), Self("MiddleClick", .trackpad, ["art.ginzburg.MiddleClick"]), karabiner,
        Self("AirBuddy", .headphones, ["codes.rambo.AirBuddy", "codes.rambo.AirBuddy-setapp", "codes.rambo.AirBuddyHelper"])
    ]

    let name: String
    let subject: DeviceModel.Category
    let identifiers: [String]

    private init(_ name: String, _ subject: DeviceModel.Category, _ identifiers: [String]) { (self.name, self.subject, self.identifiers) = (name, subject, identifiers) }

    var reason: LocalizedStringResource {
        subject == .keyboard
            ? "Both apps can remap keys. If a key behaves unexpectedly, turn off one mapping." : "Both apps can change the same device settings. Check Login Items if the other app starts again."
    }
}

struct DeviceAppRows: View {
    @Environment(Session.self) private var session
    let apps: [DeviceApp]

    var body: some View {
        let others = session.access.otherApps
        others.failures.first.map { failure in
            SettingRow("Some background items could not be read", symbol: "exclamationmark.triangle", issue: failure) { Button("Login Items", action: SMAppService.openSystemSettingsLoginItems) }
        }
        ForEach(apps, id: \.self) { app in
            let activity = others.activity(of: app)
            let detail: LocalizedStringResource =
                switch activity.state {
                case .application: app.reason
                case .systemService: "A system service is running. Review its background item in Login Items."
                case .helper: "A helper is running. Use its app to stop it."
                case .otherSession: "Running in another user’s session."
                case .loginItem: "Enabled in Login Items."
                case .stopped: "Stopped"
                }
            SettingRow("\(app.name)", symbol: app.subject.symbol, needsAttention: activity.state != .stopped, detail: detail) {
                HStack {
                    if activity.managed { Button("Login Items", action: SMAppService.openSystemSettingsLoginItems).accessibilityLabel(Text("Open Login Items for \(app.name)")) }
                    activity.applications.map { processes in
                        AsyncActionButton("Quit", onFailure: { session.report($0) }) { try await processes.requestTermination() }.accessibilityLabel(Text("Quit \(app.name)"))
                    }
                    if activity.state == .stopped { Glyph(.system("checkmark.circle.fill"), label: Text("Stopped")).foregroundStyle(.theme(.secondary)).help("Stopped") }
                }
            }.help(Text(app.reason)).contextMenu { Button("Open Login Items", action: SMAppService.openSystemSettingsLoginItems) }
        }
    }
}
