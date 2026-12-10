internal import AppKit
internal import Testing
internal import Windowing

@Suite("Windowing Observation")
struct ObservationTests {
    // --- [OPERATIONS] ------------------------------------------------------------------

    @Test
    func detachedWindowStateAndChromeHeightMath() {
        let detached = WindowState.detached
        let detachedWindowNumberZero = detached.windowNumber == 0
        let detachedChromeZero = detached.chromeHeight == 0
        let detachedScreenZero = detached.availableScreenHeight == 0
        #expect(detachedWindowNumberZero)
        #expect(detachedChromeZero)
        #expect(detachedScreenZero)
        #expect(detached.isOccluded)

        let state = WindowState(
            windowNumber: 42,
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            contentLayoutRect: CGRect(x: 0, y: 0, width: 800, height: 562),
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            screenVisibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 876),
            backingScaleFactor: 2,
            isKey: true,
            isMain: true,
            isVisible: true,
            isOccluded: false,
            isActiveApplication: true,
        )
        let chromeHeight38 = state.chromeHeight == 38
        let availableHeight838 = state.availableScreenHeight == 838
        #expect(chromeHeight38)
        #expect(availableHeight838)
    }

    @MainActor
    @Test
    func observerRegistryDeduplicatesPerWindowAndTearsDownOnClose() {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 400, height: 300),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false,
        )
        window.isReleasedWhenClosed = false
        let firstObserver = WindowObserver.for(window)
        let secondObserver = WindowObserver.for(window)
        let sameIdentity = firstObserver === secondObserver
        let existingMatches = WindowObserver.existing(for: window) === firstObserver
        let contentSizeMatches = firstObserver.state.contentLayoutRect.size == CGSize(width: 400, height: 300)
        let hasChromeHeight = firstObserver.state.chromeHeight > 0
        #expect(sameIdentity)
        #expect(existingMatches)
        #expect(contentSizeMatches)
        #expect(hasChromeHeight)

        var recordedEvents: [WindowEvent] = []
        let token = firstObserver.addHandler { event, _ in
            recordedEvents.append(event)
        }
        window.setFrame(NSRect(x: 60, y: 80, width: 480, height: 320), display: false)
        firstObserver.synchronize()
        let resizedMatches = firstObserver.state.frame.size == CGSize(width: 480, height: 320)
        let recordedWidthChange = recordedEvents.contains { event in
            if case .stateChanged(let next) = event {
                return next.frame.width == 480
            }
            return false
        }
        #expect(resizedMatches)
        #expect(recordedWidthChange)

        firstObserver.removeHandler(token)
        let countBeforeRemoved = recordedEvents.count
        window.setFrame(NSRect(x: 60, y: 80, width: 500, height: 320), display: false)
        firstObserver.synchronize()
        let countUnchanged = recordedEvents.count == countBeforeRemoved
        #expect(countUnchanged)

        var frameChangeObserved = false
        let frameToken = firstObserver.addHandler { event, state in
            if case .stateChanged = event, state.frame.width == 540 {
                frameChangeObserved = true
            }
        }
        window.setFrame(NSRect(x: 60, y: 80, width: 540, height: 320), display: false)
        if let contentView = window.contentView {
            NotificationCenter.default.post(NSView.FrameDidChangeMessage(view: contentView), subject: contentView)
        }
        #expect(frameChangeObserved)
        firstObserver.removeHandler(frameToken)

        window.close()
        let observerCleared = WindowObserver.existing(for: window) == nil
        #expect(observerCleared)
    }

    @MainActor
    @Test
    func observerDeliversPretransitionEventsSynchronously() {
        let application = NSApplication.shared
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let otherWindow = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        otherWindow.isReleasedWhenClosed = false
        defer { otherWindow.close() }

        let observer = WindowObserver.for(window)
        var events: [WindowEvent] = []
        let token = observer.addHandler { event, _ in events.append(event) }
        defer { observer.removeHandler(token) }
        let center = NotificationCenter.default
        center.post(NSWindow.WillMiniaturizeMessage(window: otherWindow), subject: otherWindow)
        #expect(!events.contains(.willMiniaturize))

        center.post(NSWindow.WillMiniaturizeMessage(window: window), subject: window)
        center.post(NSWindow.WillEnterFullScreenMessage(window: window), subject: window)
        center.post(NSWindow.WillBeginSheetMessage(window: window), subject: window)
        center.post(NSApplication.WillResignActiveMessage(), subject: application)
        let expected: [WindowEvent] = [.willMiniaturize, .willEnterFullScreen, .willBeginSheet, .willResignActive]
        let matched = events.filter(expected.contains) == expected
        #expect(matched)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func observerReceivesActiveSpaceChangesFromWorkspaceCenter() async {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let workspace = NSWorkspace()
        let workspaceCenter = NotificationCenter()
        let observer = WindowObserver(window: window, workspace: workspace, workspaceCenter: workspaceCenter)
        let events = observer.events()
        workspaceCenter.post(NSWorkspace.ActiveSpaceDidChangeMessage(), subject: workspace)

        let received = await events.first { @Sendable event in event == .activeSpaceChanged }
        let receivedActiveSpace = received == .activeSpaceChanged
        #expect(receivedActiveSpace)
    }

    @MainActor
    @Test
    func chromeConfigurationAppliesPropertiesAndEditMenuInstallsOnce() {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false,
        )
        window.isReleasedWhenClosed = false
        let chrome = WindowChromeConfiguration(
            titlebarAppearsTransparent: true,
            titleVisibility: false,
            isMovableByWindowBackground: true,
            allowsToolTipsWhenApplicationIsInactive: true,
            hiddenButtons: [.miniaturize],
            disabledButtons: [.close],
            toolbarStyle: .unifiedCompact,
            hasShadow: false,
            ignoresMouseEvents: true,
        )
        WindowChrome.apply(chrome, to: window)
        let titleVisibilityHidden = window.titleVisibility == .hidden
        let miniaturizeHidden = window.standardWindowButton(.miniaturizeButton)?.isHidden == true
        let closeDisabled = window.standardWindowButton(.closeButton)?.isEnabled == false
        let unifiedCompact = window.toolbarStyle == .unifiedCompact
        #expect(window.titlebarAppearsTransparent)
        #expect(titleVisibilityHidden)
        #expect(window.isMovableByWindowBackground)
        #expect(window.allowsToolTipsWhenApplicationIsInactive)
        #expect(miniaturizeHidden)
        #expect(closeDisabled)
        #expect(unifiedCompact)
        #expect(!window.hasShadow)
        #expect(window.ignoresMouseEvents)

        let installedFirst = EditMenu.install()
        let installedSecond = EditMenu.install()
        #expect(installedFirst)
        #expect(!installedSecond)
    }
}
