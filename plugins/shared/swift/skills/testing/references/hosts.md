# [HOSTS]

Package tests run in a plain process with no bundle identifier, no entitlement, and grants of the terminal that started them. Code needing one of these is tested in the smallest host that has it, and everything it decides moves to a function tested without one.

## [01]-[CHOICE]

| [INDEX] | [NEED]                                               | [BUNDLE]                                              |
| :-----: | :--------------------------------------------------- | :---------------------------------------------------- |
|  [01]   | Values, files, processes, Metal, views under events  | Package test target                                   |
|  [02]   | Entitlement, bundle identifier, notification center  | Unit testing bundle hosted by the signed app          |
|  [03]   | Whole app through its interface, launch, App Intents | UI testing bundle, its code outside the app's process |
|  [04]   | Privacy grant (screen, Accessibility, input)         | Plan for a signed session on a machine granted ahead  |

- `Bundle.main` of a package test is the toolchain's helper folder, so code reading `Info.plist` takes its values as parameters
- `Bundle.module` finds files a test target declares as `resources`, in every runner
- `UNUserNotificationCenter.current()` raises an exception in a process with no bundle, which ends the whole target
- Adding an item with `kSecUseDataProtectionKeychain` returns `errSecMissingEntitlement` there, so a package test takes a closure in place of it
- Hosted bundles launch their app first, so its startup checks for a test run or its windows and network calls join every unit test

## [02]-[VIEWS]

Package tests host a view in a window beyond every screen, which takes events without activating an app or becoming key. State and decisions belong to a model tested without one, and a hosted test proves that an event reaches it:

```swift
@MainActor @Test func clickAddsOne() throws {
    let counter = Counter(), frame = NSRect(x: -9_000, y: -9_000, width: 80, height: 40)
    let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: AddButton(counter: counter))
    window.orderBack(nil)
    defer { window.close() }
    try [NSEvent.EventType.leftMouseDown, .leftMouseUp].forEach { type in
        let click = NSEvent.mouseEvent(
            with: type, location: NSPoint(x: 40, y: 20), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        try window.sendEvent(#require(click))
    }
    #expect(counter.count == 1)
}
```

| [INDEX] | [CHECK]                                    | [REACHED_BY]                                                         |
| :-----: | :----------------------------------------- | :------------------------------------------------------------------- |
|  [01]   | `onAppear`, `.task`, `onChange`            | `NSHostingView` with a frame, `layoutSubtreeIfNeeded()`, no window   |
|  [02]   | Button, gesture, `mouseDown(with:)`        | `sendEvent` of a mouse event to a window ordered in, as above        |
|  [03]   | `keyDown(with:)`                           | `makeFirstResponder(view)`, then `sendEvent` of a key event          |
|  [04]   | `onSubmit` of a `TextField`                | Its `NSTextField` as first responder, text through `currentEditor()` |
|  [05]   | Target and action of an `NSControl`        | `performClick(nil)`, no window                                       |
|  [06]   | Accessibility labels, identifiers, actions | `XCUIApplication` in a UI testing bundle                             |

- Windows never ordered in drop mouse events with no report, so a test that a disabled button does nothing passes there for every button
- `NSHostingView` returns no accessibility children in a package test, so a lookup by identifier finds nothing there
- Work a view starts in `.task` is awaited through its dependency or model, as the view gives a test nothing to await

## [03]-[GRANTS]

Grants belong to the process macOS holds responsible, which is the terminal or editor that ran `swift test`. Preflight calls read a grant with no dialog, so they stand in an `.enabled(if:)`:

| [INDEX] | [GRANT]          | [PREFLIGHT]                        |
| :-----: | :--------------- | :--------------------------------- |
|  [01]   | Screen recording | `CGPreflightScreenCaptureAccess()` |
|  [02]   | Accessibility    | `AXIsProcessTrusted()`             |
|  [03]   | Posting events   | `CGPreflightPostEventAccess()`     |
|  [04]   | Reading events   | `CGPreflightListenEventAccess()`   |

- `LAContext` with `interactionNotAllowed` fails a Keychain read in place of asking, under `kSecUseAuthenticationContext` and for no legacy item
- Suites passing on a developer's machine through its terminal's grants skip elsewhere, so their plan asserts how many tests ran
- Grants hold a code signing requirement, so a host signed ad hoc loses its grant at each build and one signed by a team keeps it
- `codesign -d --entitlements - <app>` prints what a host was signed with, as a missing entitlement reads as a failed call and no build error

## [04]-[SYSTEM_LIMITS]

- Socket paths hold 104 bytes, and a folder from `.itemReplacementDirectory` takes nearly all of them, so sockets stand in a short folder under `/tmp`
- Listeners bind port 0 and yield the port they received into a stream their client reads first, as another case can take a port probed free
- Child processes of a test end with it only when it terminates them, so a trait's `defer` does, and a trap leaves them running
- Locale, time zone, and calendar come from the machine, so functions take them and a test passes `en_US_POSIX` and a fixed zone

## [05]-[APP_INTENTS]

`AppIntentsTesting` runs intents by name in the launched app, out of the test's process, so it stands in a UI testing bundle signed by the app's team, and Xcode 27.3 runs Swift Testing suites there beside `XCUIAutomation`:

```swift
import AppIntentsTesting
import Testing
import XCUIAutomation

@MainActor @Suite struct OrderIntentTests {
    let definitions = IntentDefinitions(bundleIdentifier: "com.example.shop")

    init() { XCUIApplication().launch() }

    @Test func placedOrderIsFound() async throws {
        try await definitions.intents["ResetOrders"].makeIntent().run()
        let placed: AnyAppEntity = try await definitions.intents["PlaceOrder"].makeIntent(item: "Tea", count: 2).run().value
        let found = try await definitions.entities["OrderEntity"].entities(matching: "Tea")
        #expect(found == [placed])
    }
}
```

- Parameter names and types are checked at run time, so a renamed parameter fails its test and no build
- Values come back through a stated type (`let count: Int = try result.value`), and an entity through `AnyAppEntity`
- State is prepared by intents that exist for tests, under `#if DEBUG` with `isDiscoverable` `false`, as the test shares no memory with the app
- Decisions of `perform()` belong to a function the intent calls, tested in the package with no launch
