# [AUTOMATION]

Agents use Rasad and Atelier to inspect and drive macOS applications. Both expose `inspect` through the same Swift and TypeScript libraries.

## [01]-[PARTS]

[Rasad](../products/macos/rasad/server/main.ts) and [Atelier](../products/apps/adobe/atelier/server/main.ts) each run a server built from [AutomationToolkit](../libs/typescript/ai/automation-tools/toolkit.ts). Each entry point supplies instructions and selects the scripts, object renders, log folders and interface descriptions its tools support.

- `AutomationToolkit.serve` starts a product from its launch agent, and `program` starts one from a terminal or an MCP client over stdio
- `AutomationTools.Limits` holds what an answer returns where a call names no number, and each server flag changes one limit
- `--longest-side` defaults to 1568 pixels, the longest side every Claude model reads unscaled
- `--key-frames`, `--rows` and `--log-entries` bound a recording, one read of a collection, and `inspect` log results
- `AutomationToolkit.layerNoDeps` adds the tools, or those named in `tools`, to any other MCP server
- Tools of a product act on the application an agent chose through the `Target` service the layer provides

Atelier claims the `com.adobe.` bundle prefix through `AutomationServerClaim` in `Info.plist`, the key `AutomationServer.Configuration.claimKey` names, and drives matching applications alone. Rasad lists them with the server that owns them (`drivenBy`), refuses to open them and drives every other application.

Atelier adds Adobe behavior to the shared tools:
- Scripting dictionaries come from Adobe's caches
- `execute_script` type-checks UXP scripts of applications with TypeScript declarations and refuses a failing body before it runs
- `view` renders a document object through the linked UXP plug-in without a window
- `inspect` joins UXP interface descriptions and Adobe toolbars to the Accessibility tree
- Tools of linked plug-ins and Adobe's own MCP servers appear beside the shared tools

Each Adobe application states itself once for both programs that use it:
- `<Application>.layer` (`./application`) is the application inside its plug-in, over the contract `UxpApplication` (`@rasm/uxp/application`)
- `<Application>Product` (`./product.node`) is the application from outside, stated with `satisfies AdobeProduct` (`@rasm/adobe-installation/product`)
- `UxpLink.layer` (`@rasm/uxp/link`) connects a plug-in to Atelier, and `protocols` adds what its server can ask beyond scripts, renders and events

## [02]-[RUNTIME]

Rasad and Atelier each run a Node process and a Swift process.

```mermaid
flowchart LR
    agent(["Agent"])
    node["Node server<br/>launchd agent, localhost port"]
    swift["Swift automation server<br/>the app's own executable"]
    apps(["Mac applications"])

    agent -->|MCP over HTTP| node
    node -->|JSON lines on stdin and stdout| swift
    swift -->|Accessibility, Apple Events, window server, screen capture| apps
```

Opening Rasad or Atelier starts both processes:
1. Opening the app from Applications registers launch agent `<bundle identifier>.server` on the port its plugin `.mcp.json` URL names
2. `launchd` holds the port and starts `Contents/Helpers/<product> Server`, the Node server built from the product's `server/main.ts`
3. Node server starts the app executable as a child process with piped stdin
4. Executable sees a pipe or socket on stdin and serves requests (`AutomationServer.main`) in place of registering the agent again

Tool calls take the same path in both products:
1. Agent calls a tool, for example `act`, over MCP
2. Tool code in `libs/typescript/ai/automation-tools` decides what to do
3. Tool sends a request to the Swift server through `libs/typescript/macos/automation/client.ts`
4. `AutomationRequest` in [AutomationServer.swift](../libs/swift/macos/Automation/AutomationServer.swift) decodes and dispatches the request
5. `Automation` reads or drives the application and replies
6. Tool returns structured results omitting locators, element tags, and empty defaults, flattening plain labels and scalars, captures as image blocks

Swift pushes changes to installed applications, running instances, application events, interface observations and the login session. Node reads memory, thermal and system load pressure directly through `@rasm/darwin/host`.

## [03]-[REQUESTS]

[AutomationRpcs](../libs/typescript/macos/automation/rpcs.ts) declares every request. Each line holds a JSON message, and a request returns one result or a stream of chunks:
- Swift encodes variants with `_tag` and failures with `$error`, and the client keeps nested causes and each attempted input route in order
- Sessions track one running instance each, serialize window, dialog and control updates and read back once notifications settle
- Accessibility workers batch reads and order requests by priority, and a new sheet interrupts a walk through its parent
- Pointer points are `[x, y, pressure, tiltX, tiltY]` or an object that also states `rotation`, `tangentialPressure` and `absoluteZ`. `stylus` identifies the pen, and a scroll takes a third distance for depth
- An application read includes windows, menu bars, status items and visible menus in one request. Use `.menus` on `ApplicationSession` for a menu-only read
- Interface trees name menus by their opener and mark unshown menus `closed`. Panels, popovers and dialogs a menu opens stay open after the call
- Interface maps remember containers other than web areas and toolbars between runs, and each handle keeps its own references into the tree
- `inspect` groups matches under their containers, and a waiting call skips notifications that leave the tree unchanged

### [03.1]-[ACCESSIBILITY]

[AccessibilityControl](../libs/swift/macos/AccessibilityControl) owns Accessibility elements, typed reads and writes, actions, notifications and hierarchy capture. [WindowServer](../libs/swift/macos/WindowServer) associates those elements with windows and owns display and Space operations. [Automation](../libs/swift/macos/Automation) keeps session references, routes input and records action outcomes.

Use one client for related reads. `withClient` awaits `finish()` on exit, so return the values you need outside the scope.

```swift
import AccessibilityControl
import AppKit

func windowTitle(in application: NSRunningApplication) async throws(AccessibilityError) -> String {
    try await AccessibilityClient.withClient { client async throws(AccessibilityError) in
        let window = try await client.application(application).focusedWindow()
        return try await window.title()
    }
}
```

- `try await window.observations(\.title, \.position)` reads both in one request and returns a `Result` for each position, including repeated keys. Call `get()` on each where both must succeed. A failure of the whole request still throws
- Writable bindings accept `assign:`. An unanswered write or action such as `try await button.perform(.press)` may already have taken effect
- Use `withNotifications` for a scoped stream. Its `registrations` map reports which notifications the application refused, and `requiringAll: true` throws the first refusal instead. Run it in a `Task` to keep a subscription past the current scope
- For a manually managed client, `close()` rejects new work and cancels queued requests. `await client.finish()` also waits for active calls
- Bound `hierarchy` through `Hierarchy.Request.bounds` (depth, nodes, attributes, items). The default mode reads each element separately
- Pass `allowing:` to exclude references before following them. Rejected references keep their slot as unresolved. Use `expanding:` to stop at a node while keeping its reading. Both options use protected, per-element reads
- `.bulk()` recovers through individual reads. `.bulk(required: true)` throws for unsupported requests and preserves errors in returned nodes
- Use `xml(content:redaction:)` with `.metadata` to omit user text. The default redaction `.unconfirmed` also leaves out content whose protection was not read, and `.protected` leaves out only content known to be protected

### [03.2]-[INSPECTION]

For Adobe document changes, use Atelier's document tools or `execute_script`. For interface work, start with the semantic tree that `act` and `view` use. Native reads through [`inspect`][handler] expose macOS Accessibility (AX) data before Automation classifies controls and Atelier adds plug-in content.

1. Call `applications` with `{"action":"list"}`. Use `drivenBy` to select the server, then pass `{"action":"open","application":"<instance ID>"}`
2. Reuse the server's `handle`. Identify the window and control in the returned tree or call `inspect` with `find` and `kind`
3. Continue a collection with `next.in` and `next.from` as `in` and `from`. Treat `remembered` entries as earlier observations
4. For a missing or ambiguous control, inspect the smallest native branch that can explain the difference

Use `find`, `kind`, `unopened`, `from` and `wait` on semantic reads. For native reads, choose one of `query`, `inspection` or `parameterized` per call. A point or session reference alone selects `inspection`. For logs or a failed process, pass `diagnostics` alone with the handle. This works without a target.

| [INDEX] | [GOAL]                     | [INSPECT_ARGUMENTS]                                     | [RESULT]                    |
| :-----: | :------------------------- | :------------------------------------------------------ | :-------------------------- |
|  [01]   | Identify focus             | `{"in":{"_tag":"focused"},"inspection":{"maxDepth":0}}` | `inspection.root`           |
|  [02]   | Identify a visible control | `at: [x, y]` with the `image` ID from `view` as `space` | Hit node and actions        |
|  [03]   | Find native elements       | `query` with `candidates`, `matching` and `attributes`  | `query.matches`             |
|  [04]   | Discover capabilities      | `details` and `checkingSettable` in the same read       | Per match or node           |
|  [05]   | Read text or geometry      | `in` with an element reference and `parameterized`      | `parameterized.observation` |
|  [06]   | Investigate a stall        | `diagnostics` with `application` set to the instance ID | `diagnostics`               |

Point inspections default to the hit element, including geometry and action descriptions. Use `in` to restrict the hit to a window. Other inspections default to the root and one level of children. Omit both `in` and `at` in a native request to start at the application.

To discover the focused element's supported reads without fetching values or walking children, call `inspect` with the current handle and these arguments.

```json
{
    "in": { "_tag": "focused" },
    "inspection": {
        "maxDepth": 0,
        "attributes": [],
        "details": ["attributeNames", "parameterizedAttributes", "actionDescriptions"],
        "checkingSettable": ["AXValue"]
    }
}
```

Use the returned `inspection.root` as `in` for subsequent reads so a focus change cannot redirect them. Match the advertised native name, such as `AXStyleRangeForIndex`, to the typed request. Choose one `parameterized` operation.

| [INDEX] | [INPUT]                | [OPERATION]                                                                         |
| :-----: | :--------------------- | :---------------------------------------------------------------------------------- |
|  [01]   | `index`                | `rangeForIndex` for a character, `styleRangeForIndex` for its style run, `lineForIndex` |
|  [02]   | `start`, `end`         | `stringForRange`, `attributedStringForRange`, `rtfForRange`, `boundsForRange`             |
|  [03]   | `line`                 | `rangeForLine`                                                                      |
|  [04]   | `at`                   | `rangeForPosition`, `layoutPointForScreenPoint`                                      |
|  [05]   | `point`                | `screenPointForLayoutPoint`                                                         |
|  [06]   | `size`                 | `layoutSizeForScreenSize`, `screenSizeForLayoutSize`                                 |
|  [07]   | `column`, `row`        | `cellForColumnAndRow`                                                               |
|  [08]   | `child` reference      | `indexForChild`, `indexForChildInNavigationOrder`                                    |
|  [09]   | `frame`                | `convertRelativeFrame`                                                              |

Read a style run with `{"parameterized":{"_tag":"styleRangeForIndex","index":3}}` and the text reference as `in`. A successful range gives `location` and `length` in UTF-16 code units. Pass `location` as `start` and `location + length` as the exclusive `end` for a second read. Choose attributed text for runs, RTF for encoded data or bounds for a rectangle.

The outer `at` selects the element. A nested `at` supplies a position on that element. Both use the image or screen coordinates named by `space`. Layout `point` and `size` in either direction use the native units of the source coordinate system. A relative `frame` uses `[[x, y], [width, height]]` in the source element’s coordinates. Only screen points pass through the image transform.

### [03.3]-[CONTROL_DISCOVERY]

Suppose `inspect` with `{"find":"Snap to Grid","kind":"toggle"}` misses a checkbox in a fixture. Use `view` to locate the checkbox, then `inspect` at that point. In this example the hit node reports `AXRole` of `AXCheckBox` and `AXIdentifier` of `snapToGrid`. Reuse the observed role and identifier after the window moves. Pass the current `handle` alongside these arguments.

```json
{
    "query": {
        "candidates": { "_tag": "descendants", "depth": 4 },
        "matching": { "role": "AXCheckBox", "identifier": "snapToGrid" },
        "attributes": ["AXEnabled", "AXValue"],
        "details": ["actions"],
        "checkingSettable": ["AXValue"],
        "limit": 2
    }
}
```

Requesting two matches reveals duplicate identifiers. Narrow the search with `in: {"_tag":"window","id":42}` using the current window number. Read `query.visited` and `query.limits` before inferring absence or uniqueness. A depth limit can hide a second match.

The match includes the current state and possible actions. `writability.AXValue: false` rules out writing the value directly. An enabled checkbox can still advertise `AXPress`. When its value needs to change, pass `query.matches[0].reference` as `at` for a single press in `act`. Reuse the reference as `in` with `inspection: {"maxDepth":0,"attributes":["AXValue"]}` to read back the result.

Once `inspect` returns the labeled toggle and its value, use its semantic `ref` for routine work. For asynchronous changes, use `wait` on a semantic read or read the affected native field directly.

### [03.4]-[PARTIAL_RESULTS]

Read only the fields and relationships the task needs.

- Use `inspection.root` or a match's `{ session, slot }` as `in` for `inspect`, `of` for `view` or `at` in `act`
- Resolve references again after a session restart, slot eviction or view replacement. On `notOpen`, search from the nearest open container or the application. Keep live references and image IDs out of SDK defaults and fixtures
- Set `maxDepth`, `maxNodes` and `maxArrayCount` to bound a hierarchy. Use `relationships` to follow specific edges such as `AXChildren`
- Read `inspection.limits`, `unbound` and node errors before concluding a child is absent. An unbound element has no session reference
- For a paged edge, read `count`, `countError` and `nextOffset`. Make its parent the root and pass the next index in `arrayOffsets` under the edge name
- Each list, action description and writability result can fail independently. Read `$error` before treating a result as a value
- When `limits` includes `array`, narrow the read to one reference and raise `maxArrayCount` for longer name lists
- Use `attributeNames` for discovery. To read the bounded set of advertised values, include `allAttributes` in `inspection.details` and omit `attributes`
- Preserve `refused` and its code, `unanswered`, `malformed`, `missing`, `null` and `protected` observations. None establishes a false value
- Keep successful fields when another read fails. For `kAXErrorFailure` (`-25200`), read the error’s `recoverySuggestion` and consult `attributeNames`. Retry the failing advertised field once with the same reference, `maxDepth: 0` and `relationships: []`
- An advertised field can fail on its own. When `AXDescription` keeps failing, use the returned `AXRole` and `AXIdentifier` to locate the control. Keep the description unavailable and its error code intact
- Skip unsupported fields (`-25205`) and wait for a state change before requesting an absent value (`-25212`). For a reproducible failure, record the role, attribute, code and smallest failing request against a fixture
- Set `xml` to `metadata` inside `inspection` for a separate XML resource without user text. Structured fields follow the requested projection
- `unprotected` XML can include labels and values. Keep examples and regression cases limited to synthetic content

## [04]-[HANDLES]

Each agent has its own handle. First calls without a `handle` issue one, and results hold it only on issue or renewal. Pass it back on later calls:
- Handles hold target, attached applications, departed instance IDs, interface reads, interned refs, and waiting notices
- Server restarts restore the target, attachments, departed instance IDs and notices from `handles.sqlite`, and drop interface reads and refs
- Attached instances that exit during a server restart report their exit once it is back, and `applications open` accepts their IDs
- Calls keep their handle alive, and state clears once idle for `retention` (one hour by default), counted from the last call across server restarts
- Restarting the machine ends every handle, as it ends the sessions that hold them
- Calls passing an emptied handle restart it under the same id, and the next result names `applications open`
- Calls return `early` past `answer-within` (50 seconds by default) or on a prompt, hang or exit, and a `finished` notice holds the result
- Shared-handle answers drain queued notices before their result, and failed calls return one JSON block with `failure`, `handle`, and `notices`

## [05]-[TARGET_AND_ATTACHMENT]

Target and attachment decide what an agent hears.

- Target is the app `inspect`, `clipboard`, `act`, `execute_script`, and `view` act on. `view` of a document captures every application showing it
- `view` of `all` without a target captures every display, menu bar and Dock included
- `applications open` sets the target and reads its interface. An unanswered first read gets one more attempt while the same request owns the target. Launch, document delivery and activation happen only once
- When `open` returns a target and `unreadable`, keep the handle and use `inspect` on the affected window or focused element. Reopening a document can repeat work that already succeeded
- Attached applications are every unclaimed app a call names (`open`, single-app `list`, `close`, `inspect` with `diagnostics.application`)
- Attachments last for the handle's life, by bundle, through target changes, quits, crashes, and relaunches by any route
- Target instances and instances a running call holds use active observation, which registers the session's supported Accessibility notifications
- `act` and interface reads through `inspect` use active observation on the target
- Active observation requests `AXManualAccessibility`. The session tracks which switches to restore on passive observation or close
- When manual accessibility is unavailable and a web area answers the `engine` attribute of a probe in `SessionPolicy.webContentProbes` but not its `content` attribute, the session tries `AXEnhancedUserInterface`. The default probe finds Chromium pages that report a node ID without a language. A successful write starts `SessionPolicy.Timing.webContentDelay`
- Other attached instances use passive observation, which registers Accessibility notifications for window, sheet, and drawer creation, and for destroyed elements to see a dialog close
- Passive sessions read a window when the window server reports it, which is how they see a new dialog. Changes inside a window cause no read
- After each read a session idles for `SessionPolicy.Timing.observationIdleRatio` times as long as the read took (4 by default), so an app that never stops changing spends at most a fifth of its time answering. Steps and quits end the idle time at once
- `target.ts` watches each attached running instance once, switches the mode as handles change, and releases an instance no handle attaches
- Calls on a target no answered watch describes yet ask for their own watch, and fail once the process exits
- Failed watches reach every handle attaching the instance as a notice

Notices reaching a handle depend on its target and attachments:

| [INDEX] | [APPLICATION]        | [NOTICES]                                                                                                   |
| :-----: | :------------------- | :---------------------------------------------------------------------------------------------------------- |
|  [01]   | Target               | Everything: windows, dialogs, hides, announcements, exits                                                   |
|  [02]   | Attached, not target | Window and dialog openings with text and buttons, closures, consent prompts, hangs and their reports, exits |
|  [03]   | Not attached         | Nothing                                                                                                     |

Dialogs in an attached application other than the target name `applications open <application>` as their answer, as `act` reaches only the target. Applications no call has ever named reach no agent, so an agent working in an application launched elsewhere (a script, a test, another MCP server) names it once through `applications`.

## [06]-[STEPS]

`act` sends a step to the selected application and returns the evidence it received:
- Select an Accessibility action when available. For canvas input, pass the `image` ID returned by `view` as `space`. Use `in` to select a window
- `act`, `view` rectangles, and `inspect` point queries share the same pixel transform. Set `space: "screen"` for absolute screen points
- Image points fail with `StaleImage` once their window moves, resizes, or closes
- Omitted `space` takes the last image of the whole window, else the newest rectangle of it
- `inspect` with `at: [x, y]` reports role, attributes, and actions of the Accessibility hit, and `act` takes its session reference
- Set `through: "window"` to exclude temporary window promotion. Set `from: "focused"` to request it when the target needs local focus
- Native text fields can report a new value before their editor has applied it. For fields that advertise `AXConfirm`, `act` requests local focus before writing text. Read the affected result, such as the filtered list, before relying on the change. Submit separately only when the task calls for submission
- Background focus, chrome buttons, `Cmd+<key>`, and Chromium `contenteditable` route through `InputRoute.withActivation` or keyboard entry
- Extension-owned windows resolve to their remote input window through `inputWindows(using:)`. Chromium inputs can supply text through a text marker range when the ordinary value is unavailable
- `observe: ["pixels"]` checks for a drawing change in the element or window when visual feedback is the expected effect
- `accepted` records action acknowledgement. `posted` records the send and `delivered` confirms process receipt
- `inputDelivery` reports `posted` as a count, `processReceipt` and `uncertain` separately. A posted event with uncertain delivery stops subsequent input. Inspect the result before sending another step
- `change` and `value` report an observed result. Check `observationFailure` separately from delivery. An `unanswered` result with `processReceipt: true` can mean that the action succeeded and the subsequent read failed
- After `unanswered`, `unansweredMayHaveRun` or `noChangeSeen`, read the expected result before repeating input. For example, after Escape, confirm the dialog is gone and its parent controls are available again
- `activate` brings an application forward. Observing `foreground` does so for the action and restores the previous front application

Input can stop before delivery when it would interfere with another action.

| [INDEX] | [REASON]             | [REFUSES]                                      | [NEXT_CALL]                     |
| :-----: | :------------------- | :--------------------------------------------- | :------------------------------ |
|  [01]   | `startsWindowDrag`   | Press on a draggable background or window edge | Set the frame or name a control |
|  [02]   | `hardwareButtonHeld` | Press while the user holds a pointer button    | Retry after release             |
|  [03]   | `foregroundRequired` | Background menu bar, or `AXRaise` on a window  | `act` observing `foreground`    |

Steps on a background application keep it there through the permitted front list of LaunchServices, which holds every other application while the step runs:
- An application the list leaves out cannot come forward by click, Dock or ⌘Tab, so no hold outlasts `SessionPolicy.Timing.foregroundHold` (30 seconds by default)
- `ExitCommand` keeps a waiting shell in a session of its own, which runs `SessionPolicy.foregroundRecovery` once the server ends without cancelling it, killed or crashed included
- Each start empties the list an earlier holder left, unless a living one holds its lock

`ActionRunner` captures an `InteractionSnapshot` before and after each step. The `disturbed` field records which invariants the step broke and whether the runner restored each one.

| [INDEX] | [INVARIANT]   | [BROKEN_WHEN]                                                                        |
| :-----: | :------------ | :----------------------------------------------------------------------------------- |
|  [01]   | `pointer`     | Pointer moved while the hardware reported no motion                                  |
|  [02]   | `front`       | Target became the front application without consent                                  |
|  [03]   | `keyFocus`    | Target took key focus without consent                                                |
|  [04]   | `windowOrder` | Target window rose without consent above a window of another application it overlaps |
|  [05]   | `windowFrame` | Window that took posted input moved at the same size                                 |
|  [06]   | `keyWindow`   | Repair changed the key window of the front application                               |

- Consent is an `act` observing `foreground`
- `windowOrder` is repaired by raising the covered windows of the front application through Accessibility, rearmost first
- `repaired` is true where a reading after the repair shows the invariant restored

## [07]-[EVENTS]

Events pass from a running instance to each interested handle:
1. `ApplicationSession` turns Accessibility, window server, process, and report folder changes into an `InstanceEvent`
2. Swift pushes each event, and `client.ts` publishes it on `events`
3. `notices.ts` filters events per handle into notices without `sequence` or `at`, while `inspect` and `act` return each event's `change`
4. `handle-state.ts` in `libs/typescript/ai/mcp` queues notices on the handle, and `run-tool-call.ts` drains them to the next shared-handle call that answers

### [07.1]-[DIAGNOSTICS]

For an `early` reply, look for the matching `finished` notice before repeating a call. For an uncertain action, read the affected state first. A second press can undo the first.

For a step that may stall, request `observe: ["diagnostics"]` on `act`. Read `diagnosis` together with the step's delivery and observation evidence. To investigate further, request [process diagnostics](../libs/typescript/ai/automation-tools/handlers/diagnostics.ts) through `inspect`.

- For a hang or crash, use `{"diagnostics":{"application":"42@1700000000","since":60000,"limit":10}}` with the actual instance ID, even after exit
- For the automation server, use `{"diagnostics":{"find":"timeout","limit":10}}`. Omit the nested `application` even when a target is selected
- `since` counts milliseconds back. `limit` caps each kind of evidence. Nested `find` filters log text. Top-level `find` searches controls
- Read `diagnostics.reports` for crashes, `samples` for hangs and `logs` for server or application entries. Atelier includes available UXP logs
- Check `diagnostics.unreadable` and `diagnostics.unified` for failed reads before interpreting an empty log
- Collect unified logs while the instance runs. After exit, `unified.$error` can report `No such process` because macOS can reuse the PID. Keep the original instance ID for crash reports and hang samples

## [08]-[CHANGES]

### [08.1]-[SDK_AND_PRODUCT_DEVELOPMENT]

Target the product under development with `applications open`. Use `view` for pixels and `inspect` with `at` for the corresponding element. For keyboard focus, pass `{"in":{"_tag":"focused"},"inspection":{"maxDepth":0}}`. Save the returned reference to reread that same control after the action. Query focus again to detect a different recipient.

Use `wait` on a semantic read for interface changes. Reissue the narrow native request for current attributes or a parameterized result. Compare the affected control or output with the intended effect. A changed text field alone cannot establish that a list filtered or a request used the new input.

Import `AccessibilityControl` for typed element access or `Automation` for session queries, input and captures. Trace an `inspect` result from the [tool handler][handler] to the Swift operation that supplied it.

| [INDEX] | [OPERATION]                        | [ACCESSIBILITY_CONTROL]                   | [AUTOMATION]                        |
| :-----: | :--------------------------------- | :---------------------------------------- | :---------------------------------- |
|  [01]   | Attributes, actions and metadata   | [ElementSnapshot.swift][snapshot]         | [InterfaceQuery.swift][query]       |
|  [02]   | Parameterized reads                | [ParameterizedAttribute.swift][parameter] | [InterfaceQuery.swift][query]       |
|  [03]   | Paged relationships and XML        | [Hierarchy.swift][hierarchy]              | [Inspection.swift][projection]      |
|  [04]   | Focus changes and element lifetime | [Observer.swift][observer]                | [SessionLifecycle.swift][lifecycle] |

[snapshot]: ../libs/swift/macos/AccessibilityControl/Hierarchy/ElementSnapshot.swift
[parameter]: ../libs/swift/macos/AccessibilityControl/Attributes/ParameterizedAttribute.swift
[query]: ../libs/swift/macos/Automation/Interface/InterfaceQuery.swift
[hierarchy]: ../libs/swift/macos/AccessibilityControl/Hierarchy/Hierarchy.swift
[projection]: ../libs/swift/macos/Automation/Interface/Inspection.swift
[observer]: ../libs/swift/macos/AccessibilityControl/Notifications/Observer.swift
[lifecycle]: ../libs/swift/macos/Automation/Session/SessionLifecycle.swift

For the checkbox example, `session` is the target's existing `ApplicationSession`. The Swift query returns the same projected fields as the agent request.

```swift
let result = try await session.query(
    .init(
        candidates: .descendants(depth: 4),
        matching: .init(role: .checkBox, identifier: "snapToGrid"),
        attributes: [.enabled, .value],
        details: [.actions],
        checkingSettable: [.value],
        limit: 2
    )
)
```

Compare the SDK result with the agent's observation for the same instance, window and state. Fix the first place that loses information.

- For a missing role, label, value or action, fix the reusable control in `libs/` or the product view that supplies it
- For a value lost during a typed read, fix the binding or conversion in [AccessibilityControl](../libs/swift/macos/AccessibilityControl)
- For a missing semantic toggle, trace `.checkBox` to `.toggle` in [Control.swift][control] and its inclusion in [InterfaceTree.swift][tree]
- For a field present in Swift but absent from the tool result, compare the [query schema][schema], [handler][handler] and [tool result][tool]
- For a plug-in path reporting `Unsupported` for `nativeElement`, use Atelier's semantic path or linked document tools

[control]: ../libs/swift/macos/Automation/Interface/Control.swift
[tree]: ../libs/swift/macos/Automation/Interface/InterfaceTree.swift
[schema]: ../libs/typescript/macos/automation/interface/query.ts
[handler]: ../libs/typescript/ai/automation-tools/handlers/inspect.ts
[tool]: ../libs/typescript/ai/automation-tools/tools.ts

### [08.2]-[TOOL_EXTENSIONS]

Extend the [snapshot reader][snapshot] for new element metadata. A query can then collect it on matching elements in the same walk.

A host can advertise private or application-specific attributes. `InterfaceQuery.Parameterized.attribute(name:parameter:)` reads any of them with a scalar, text marker, text marker range, element or list, and `Criteria.attributes` matches on their values. Use the [tool schema][schema] to identify supported argument shapes. To expose another parameterized read through both servers, follow [`styleRangeForIndex`][parameter] through the existing `query` RPC.

1. Reuse the typed attribute from `AccessibilityControl`
2. Add the request to [Swift `InterfaceQuery.Parameterized`][query]. Preserve content protection, range bounds and per-field failures in the read
3. Extend [TypeScript `InterfaceQuery.Parameterized`][schema]. [`inspect`][tool] uses that schema directly
4. Change the [handler][handler] only for tool-specific work such as translating image coordinates to screen points

Use the [Swift query cases](../tests/libs/swift/macos/Automation/Interface/InterfaceQueryTests.swift) or [tool fixtures](../tests/libs/typescript/ai/automation-tools/handlers/inspect.test.ts) for regressions where the behavior changed. Repeat the agent's original operation on an owned fixture. For the checkbox, the agent should find the labeled toggle after a window move, change its state once and read the new value.

### [08.3]-[OWNERSHIP]

Keep shared behavior in `libs/` and product choices in their entry points.

- Window association, displays and Spaces -> `libs/swift/macos/WindowServer`
- Session references, input routing and captures -> `libs/swift/macos/Automation`
- Tool behavior or text -> `libs/typescript/ai/automation-tools`
- Which events become notices -> `notices.ts` in `libs/typescript/ai/automation-tools`
- When notices reach an agent -> `libs/typescript/ai/mcp/run-tool-call.ts`
- New RPC -> declare both ends in `AutomationServer.swift` and `rpcs.ts` and update the client and tool in the same change
- Failure reasons pair a case in `AutomationError.swift` with a `SEVERITY` row of the same name in `errors.ts` and a next call in `tools.ts`
- Adobe behavior every application shares -> `products/apps/adobe/atelier/server`
- Behavior of one Adobe application -> `<Application>` or `<Application>Product` in `libs/typescript/adobe/applications`
