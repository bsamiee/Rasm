# [HOSTS]

Choose the smallest host that exposes the behavior under test. A macOS package test uses the runner's process and login session. Give it its own inputs instead of discovering state from that session.

## [01]-[CHOICE]

| [INDEX] | [NEED]                                       | [BUNDLE]                                             |
| :-----: | :------------------------------------------- | :--------------------------------------------------- |
|  [01]   | Values, temporary files, local peers         | Package test target                                  |
|  [02]   | Work on a compute device (Metal, Vision)     | Package test target of its own, in an opt-in plan    |
|  [03]   | App identity or signed entitlement           | Unit testing bundle hosted by the signed fixture app |
|  [04]   | App lifecycle, visible workflow, App Intents | UI testing bundle outside the fixture app's process  |
|  [05]   | Live macOS Accessibility, screen, or input   | Dedicated macOS guest or test machine                |

- `CIContext` and Vision requests pick a device by default, so default plans take a `.useSoftwareRenderer` context and observations as values
- Pass metadata as values because `Bundle.main` identifies the host. Load package fixtures through `Bundle.module`
- CFPreferences writes (PencilKit `PKDrawing(strokes:)`) trap without a bundle identifier, which `xcodebuild`'s `xctest` agent has
- Test notification or Keychain integration in a signed host. Pass a fixture sender or store when testing client decisions
- Set a fixture identifier and service endpoints before launch. The app uses the identifier to create case data in its own container
- Use fixture records and a recording event transport. Check the input target and resulting state separately from delivery
- Run the OS contract in a dedicated macOS runner. Offscreen windows and child processes still use their login session

## [02]-[VIEWS]

Test view state without a window. To exercise AppKit dispatch in the dedicated test session, send an event directly to a fixture window.

```swift
@MainActor @Test func clickAddsOne() throws {
    let counter = Counter(), frame = NSRect(x: 0, y: 0, width: 80, height: 40)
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
- Use the fixture app's exported accessibility tree to check labels and identifiers. After an action, read the resulting value or UI from the same app
- Work a view starts in `.task` is awaited through its dependency or model, as the view gives a test nothing to await

## [03]-[GRANTS]

macOS evaluates grants for the responsible code identity. Provision grants for the signed subject and actual runner used in the dedicated test session. Read availability through the nonprompting API.

| [INDEX] | [GRANT]          | [PREFLIGHT]                        |
| :-----: | :--------------- | :--------------------------------- |
|  [01]   | Screen recording | `CGPreflightScreenCaptureAccess()` |
|  [02]   | Accessibility    | `AXIsProcessTrusted()`             |
|  [03]   | Posting events   | `CGPreflightPostEventAccess()`     |
|  [04]   | Reading events   | `CGPreflightListenEventAccess()`   |

- `LAContext` with `interactionNotAllowed` fails a Keychain read in place of asking, under `kSecUseAuthenticationContext` and for no legacy item
- Fail fixture setup when a required grant is absent
- Use `codesign -d --entitlements - <app>` to inspect the actual host when a protected API fails. Entitlements and privacy grants are separate

## [04]-[APP_INTENTS]

`AppIntentsTesting` runs intents by name in the launched app, out of the test's process, so it stands in a UI testing bundle signed by the app's team, which runs Swift Testing suites beside `XCUIAutomation`:

```swift
import AppIntentsTesting
import Foundation
import Testing
import XCUIAutomation

@MainActor struct OrderIntentTests {
    let definitions = IntentDefinitions(bundleIdentifier: "com.example.shop")

    @Test func placedOrderIsFound() async throws {
        let app = XCUIApplication()
        app.launchEnvironment["ORDER_FIXTURE_ID"] = UUID().uuidString
        app.launch()
        defer { app.terminate() }
        let placed: AnyAppEntity = try await definitions.intents["PlaceOrder"].makeIntent(item: "Tea", count: 2).run().value
        let found = try await definitions.entities["OrderEntity"].entities(matching: "Tea")
        #expect(found == [placed])
    }
}
```

- Parameter names and types are checked at run time, so a renamed parameter fails its test and no build
- Values come back through a stated type (`let count: Int = try result.value`), and an entity through `AnyAppEntity`
- Select the sample app's fixture store from `ORDER_FIXTURE_ID` at launch and exercise the app's public intents
- Serialize cases that launch the same app within a destination, as `XCUIApplication.launch()` replaces its running instance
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
- `-only-testing:` chooses what runs and still builds every target of its plan, so a suite built alone has a plan or scheme of its own

## [06]-[PLANS]

Test plans select test targets and cases and configure the test environment. Put fixture-based unit tests in the default plan and opt into plans that launch apps or require a device or privacy grant.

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

- Each configuration runs the selected tests under the conditions it varies. Put settings common to all configurations in `defaultOptions`
- `testTimeoutsEnabled` ends the test process at a test's allowance, 600 seconds until `defaultTestExecutionTimeAllowance` states less
- `testInteropMode` (`none`, `limited` by default, `complete`, `strict`) decides if XCTest API in a Swift Testing test warns, fails, or traps
- Pass one-run settings to the test runner with `TEST_RUNNER_<NAME>=<value>` on `xcodebuild`
- Set `XCUIApplication.launchArguments` or `launchEnvironment` for per-launch app values
- Select the dedicated simulator by UDID on a simulated platform. Select `platform=macOS` inside a guest or test machine for native desktop APIs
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

- `-test-repetition-relaunch-enabled YES` gives each repetition a fresh process. Files, preferences, and desktop state outlive a relaunch
- Runs of one test hide overlap with its neighbors, so a failure seen only in whole runs repeats the suite
- `-retry-tests-on-failure` reports a test that failed and then passed as passed, so continuous integration leaves it out
- `-collect-test-diagnostics never` skips the system diagnosis and log archive a failure otherwise collects
- Jobs upload the result bundle on failure as well, as their text log holds no attachment and no crash report
