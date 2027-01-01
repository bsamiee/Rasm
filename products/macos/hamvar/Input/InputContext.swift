private import AppKit
private import Applications
private import AsyncAlgorithms
private import CDarwin.IOMessage
private import Concurrency
private import CoreGraphics
private import Foundation
private import Host
private import InputMapping
private import Keyboard
private import Observation
private import Tagged
private import WindowControl

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputSession {
    func observeContext(in session: Session) async {
        await withDiscardingTaskGroup { group in
            group.addTask { @MainActor in
                await Observations({ session.store.preferences.profiles }).removeDuplicates().forEach { profiles in
                    self.update(profiles: profiles) { current in current.profile = current.device.flatMap { profiles.profile(for: Device.ID(rawValue: $0))?.rawValue } }
                }
            }
            group.addTask { @MainActor in await KeyboardLayout.InputSource.changes().forEach { source in self.update { $0.inputSource = source?.id } } }
            group.addTask { @MainActor in
                var initialized = false
                await RunningApplication.changes(of: .frontmost).forEach { result in
                    switch result {
                    case .success(let application):
                        self.update { $0.application = application?.bundleIdentifier }
                        switch application?.bundleIdentifier {
                        case let id? where initialized: self.trigger(.frontmost, app: id)
                        default: break
                        }
                        initialized = true
                    case .failure(let error): session.report(error)
                    }
                }
            }
            group.addTask { @MainActor in
                await RunningApplication.bundleChanges().forEach { opened, closed in
                    closed.sorted().forEach { self.trigger(.closed, app: $0) }
                    opened.sorted().forEach { self.trigger(.opened, app: $0) }
                }
            }
            group.addTask { @MainActor in
                let height = NSWindow.frameRect(forContentRect: .zero, styleMask: .titled).height
                await session.windows.snapshots().forEach { desktop in
                    let focus = desktop.windows.first { $0.id == desktop.focusedWindowID }
                    self.router.desktop(desktop, titleHeight: height)
                    self.update { current in
                        current.window = focus?.title
                        current.display = desktop.activeDisplayID?.rawValue
                    }
                }
            }
            group.addTask { @MainActor in
                let center = NotificationCenter.default
                let resets = merge(
                    center.signals(of: Date.self, for: .systemClockDidChange), center.signals(of: TimeZone.self, for: .systemTimeZoneDidChange),
                    NSWorkspace.shared.notificationCenter.signals(of: NSWorkspace.self, for: .didWake))
                let hours = chain(CollectionOfOne(()).async, resets).flatMapLatest { _ in
                    let calendar = Calendar.autoupdatingCurrent
                    let changes = AsyncStream<Int>(unfolding: {
                        let now = Date.now
                        switch calendar.dateInterval(of: .hour, for: now)?.end {
                        case let next?:
                            do { try await Task.sleep(for: .seconds(next.timeIntervalSince(now))) } catch { return nil }
                            return calendar.component(.hour, from: .now)
                        case nil: return nil
                        }
                    })
                    return chain(CollectionOfOne(calendar.component(.hour, from: .now)).async, changes)
                }
                await hours.removeDuplicates().forEach { hour in self.update { $0.hour = hour } }
            }
            group.addTask { @MainActor in
                do throws(HostError) {
                    let power = try SystemSleep.powerChanges(acknowledgment: .manual)
                    await power.forEach { change in
                        switch change.message {
                        case .willSleep: self.unstick()
                        default: break
                        }
                        do throws(HostError) { try change.allow() } catch { session.report(error) }
                    }
                } catch { session.report(error) }
            }
        }
    }

    private func trigger(_ change: ApplicationEvent, app: String) { router.send(NormalizedInput(trigger: .application(change), edge: .pulse, timestamp: .inputTime), application: app) }
}
