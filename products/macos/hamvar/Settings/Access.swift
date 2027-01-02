private import Containers
private import Encoding
private import Files
internal import Foundation
private import Host
internal import Hosting
private import InputMapping
internal import Interface
internal import Observation
internal import Privacy
internal import PrivacyUI

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class Access {
    private enum Feature: String {
        case input
        case control
        case nearbyDevices
        case mobileDevices
        case keyboard
        case alerts
        case urgentAlerts
    }

    let permissions = PermissionMonitor(relaunch: { AppLifecycle.terminate(then: .reopen) })
    private(set) var keyboardService: Result<(service: LaunchdService, name: String), HostingError>?
    let login = LoginItem()
    let fileAccess = ActionRun()
    let otherApps = ApplicationGroupMonitor(DeviceApp.all, identifiers: \.identifiers)

    // --- [GRANTS]

    func configure(in session: Session) async {
        keyboardService = await Result { () async throws(HostingError) in try await LaunchdService.daemon() }
        func uses(_ isUsed: @escaping @MainActor @Sendable (Preferences) -> Bool) -> @MainActor @Sendable () -> Bool {
            { [weak session] in session.map { session in isUsed(session.store.value) } ?? false }
        }
        let notifications = Permission.notifications()
        let input = PermissionList.Item(.listenEvent, reason: "Reads the mice, trackpads and keyboards you use.", symbol: .system("hand.raised"))
        let events = PermissionList.Item(.eventTap, reason: "Listens for clicks, scrolls and keys that trigger bindings.", symbol: .system("hand.tap"))
        let control = PermissionList.Item(.accessibility, reason: "Finds and moves windows in other apps.", symbol: .system("accessibility"))
        let output = PermissionList.Item(.postEvent, title: "Clicks and scrolls", reason: "Sends the clicks, scrolls and keys your bindings name.", symbol: .system("cursorarrow.click.2"))
        permissions.features = [
            PermissionFeature(
                Feature.input, title: "Bindings and pointer settings", reason: "Use your devices to trigger shortcuts and send clicks, keys or scrolls to other apps.",
                symbol: .system(DeviceModel.Category.mouse.symbol), items: [input, events, output],
                isUsed: uses { preferences in !preferences.snapshot.activeBindings().isEmpty || !preferences.profiles.isEmpty || preferences.keyboard.keysWithoutDevice }),
            PermissionFeature(
                Feature.control, title: "Windows", reason: "Windows follow the pointer, take the first click and scroll without focus.", symbol: .system("macwindow"), items: [events, control, output],
                isUsed: uses { preferences in preferences.windows.focusFollowsPointer || preferences.windows.clickThrough || preferences.windows.scrollToRaise }),
            PermissionFeature(
                Feature.nearbyDevices, title: "Devices and batteries", reason: "Lists nearby mice, keyboards and headphones with their batteries, and connects them.",
                symbol: .system(DeviceModel.Category.headphones.symbol),
                items: [PermissionList.Item(.bluetooth, reason: "Finds nearby devices and reads their batteries.", symbol: .system("dot.radiowaves.left.and.right"))]),
            PermissionFeature(
                Feature.mobileDevices, title: "iPhone, iPad and Apple Watch batteries", reason: "Reads them over Wi-Fi while they are not plugged in.", symbol: .system("iphone"),
                items: [PermissionList.Item(.localNetwork(), reason: "Finds the devices paired with this Mac.", symbol: .system("network"))], isOptional: true),
            keyboardService?.success.map { endpoint in
                PermissionFeature(
                    Feature.keyboard, title: "Keyboard mappings", reason: "Use the keys you assigned on each keyboard, including at the login window.",
                    symbol: .system(DeviceModel.Category.keyboard.symbol),
                    items: [
                        PermissionList.Item(
                            endpoint.service.permission(title: "Background service"), reason: "A background service reads the keyboards and types for them.", symbol: .system("gearshape"))
                    ], isUsed: uses(\.keyboard.remap))
            },
            PermissionFeature(
                Feature.alerts, title: "Battery and firmware alerts", reason: "Tells you when a battery runs low, is charged, or a device has new firmware.", symbol: .system("battery.25percent"),
                items: [PermissionList.Item(notifications, reason: "Shows alerts and plays their sounds.", symbol: .system("bell.badge"))], isOptional: true),
            PermissionFeature(
                Feature.urgentAlerts, title: "Low battery alerts during Focus", reason: "Let low battery alerts through when other notifications are silenced.",
                symbol: .system("bell.and.waves.left.and.right"),
                items: [
                    PermissionList.Item(notifications, symbol: .system("bell.badge")),
                    PermissionList.Item(.timeSensitiveNotifications, symbol: .system("bell.and.waves.left.and.right"), prerequisite: notifications)
                ], isOptional: true)
        ].compactMap(\.self)
    }

    // --- [LIFETIME]

    func run(in session: Session) async {
        await withDiscardingTaskGroup { group in
            group.addTask { await self.permissions.run() }
            group.addTask { await self.login.run(refreshingOn: self.permissions.refreshes) }
            await otherApps.run(refreshingOn: permissions.refreshes) { session.report($0) }
            group.cancelAll()
        }
    }
}
