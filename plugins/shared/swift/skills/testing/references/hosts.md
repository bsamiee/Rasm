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

## [04]-[APP_INTENTS]

`AppIntentsTesting` runs intents by name in the launched app, out of the test's process, so it stands in a UI testing bundle signed by the app's team, which runs Swift Testing suites beside `XCUIAutomation`:

```swift
import AppIntentsTesting
import Testing
import XCUIAutomation

@MainActor struct OrderIntentTests {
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

## [05]-[SELECTION]

Test products from `build-for-testing` run in any folder, so one build serves many selections:

```sh
xcodebuild test-without-building -testProductsPath <build>.xctestproducts -destination 'platform=macOS' -resultBundlePath <run>.xcresult \
  -only-testing:'<Target>/<Suite>/<test>()'
```

- `-enumerate-tests -test-enumeration-style flat` beside a `-destination` prints each identifier as `-only-testing` takes it, and runs nothing
- `-only-testing:@<path>` and `-skip-testing:@<path>` read a file of identifiers, one a line, so a job reruns a failure list as given
- `-resultBundlePath` fails for a path that exists, so each run names a new one
- Plans select by `selectedTags` and `skippedTags`, so a tag on a suite moves it between plans with no edit to their files

## [06]-[PLANS]

Test plans hold the environment a run needs (`SWIFT_BACKTRACE`, Metal validation), as a shell variable reaches no test process:

```json
{
  "configurations": [{ "id": "<uuid>", "name": "<name>", "options": {} }],
  "defaultOptions": {
    "environmentVariableEntries": [{ "key": "MTL_SHADER_VALIDATION", "value": "1" }],
    "testInteropMode": "strict",
    "testTimeoutsEnabled": true
  },
  "testTargets": [{ "target": { "containerPath": "container:<project>", "identifier": "<Target>", "name": "<Target>" } }],
  "version": 1
}
```

- Each configuration reruns every selected test, so a plan holds one configuration with its environment in `defaultOptions`
- `testInteropMode` (`none`, `limited` by default, `complete`, `strict`) decides if XCTest API in a Swift Testing test warns, fails, or traps
- `testTimeoutsEnabled: true` caps each test at the execution allowance (10 minutes when unset), and `.timeLimit` tightens it per test
- `TEST_RUNNER_<NAME>=<value>` before `xcodebuild` sets `<NAME>` in the test process for one run, without an edit to a plan
- Tests needing a grant, a device, or a person stand in a plan that a machine holding them runs, as a skip elsewhere reads as green
- Build caches keyed by source files replay a green result, so a test reading machine state (a GPU, a grant, an installed app) runs uncached

## [07]-[RESULTS]

Text output of `xcodebuild` shows progress, and its result bundle holds every failure, which starts from its summary:

```sh
xcrun xcresulttool get test-results summary --path <run>.xcresult --compact
xcrun xcresulttool get test-results test-details --path <run>.xcresult --test-id '<Suite>/<test>()' --compact
xcrun xcresulttool export attachments --path <run>.xcresult --output-path <folder> --only-failures
```

| [INDEX] | [FIELD]                                       | [READ_AS]                                                             |
| :-----: | :-------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | `result` is `unknown`, no tests counted       | Run ended before its tests, so its build log or runner launch decides |
|  [02]   | `testFailures[].testIdentifierString`         | Identifier `--test-id` takes, and `-only-testing` after `<Target>/`   |
|  [03]   | `failureText` opens with `Crash:`             | Trap or signal, with its `.ips` report under `export attachments`     |
|  [04]   | `Arguments` nodes in `get test-results tests` | Each case of a parameterized test, failed one included                |
|  [05]   | `Runtime Warning` nodes                       | Main thread checker and similar findings, which fail no test          |
|  [06]   | `skippedTests` above what a plan expects      | Condition traits refused this machine                                 |

- `Restarting after unexpected exit, crash, or test timeout` follows a process that ended, and tests it had started without a result are the suspects
- `export attachments` writes a `manifest.json` naming the test each file came from
- `compare <run>.xcresult --baseline-path <earlier>.xcresult --test-failures` separates a new failure from a standing one
- `export diagnostics --output-path <folder>` writes what the test process printed, a trap's text included
- `get build-results` holds compiler errors of a run with no tests
- Bundles without an `Info.plist` come from a run killed before it ended, and every `get` refuses them

## [08]-[REPETITION]

Intermittent failures reproduce under repetition, and each option decides when it stops:

```sh
xcodebuild test-without-building -testProductsPath <build>.xctestproducts -destination 'platform=macOS' \
  -only-testing:'<Target>/<Suite>/<test>()' -test-iterations 500 -run-tests-until-failure
```

- `-test-repetition-relaunch-enabled YES` starts a process for each repetition, so a failure that goes away came from state an earlier one left
- Runs of one test hide overlap with its neighbors, so a failure seen only in whole runs repeats the suite
- `-retry-tests-on-failure` reports a test that failed and then passed as passed, so continuous integration leaves it out
- `-collect-test-diagnostics never` skips the system diagnosis and log archive a failure otherwise collects
- Jobs upload the result bundle on failure as well, as their text log holds no attachment and no crash report
