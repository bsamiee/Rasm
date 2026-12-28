# [AUTOMATION]

Rasad and Atelier read and drive macOS applications through Accessibility actions, application scripting, and process-targeted input.

## [01]-[PARTS]

Rasad and Atelier share an automation server. Each product supplies an entry point and instructions, passing its application scripts, object renders, log folders and interface descriptions to `AutomationToolkit.layer`.

- `AutomationToolkit.serve` starts a product from its launch agent, and `program` starts one from a terminal or an MCP client over stdio
- `AutomationTools.Limits` holds what an answer returns where a call names no number, and each server flag changes one limit
- `--longest-side` defaults to 1568 pixels, the longest side every Claude model reads unscaled
- `--key-frames`, `--rows` and `--log-entries` bound a recording, one read of a collection, and `diagnostics`
- `AutomationToolkit.layerNoDeps` adds the tools, or those named in `tools`, to any other MCP server
- Tools of a product act on the application an agent chose through the `Target` service the layer provides

Atelier claims the `com.adobe.` bundle prefix through `AutomationServerClaim` in `Info.plist` and drives matching applications alone. Rasad lists them with the server that owns them (`drivenBy`), refuses to open them and drives every other application.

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

Each product runs as a Node process and a Swift process:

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
- Interface trees name menus by their opener and mark unshown menus `closed`. Panels, popovers and dialogs a menu opens stay open after the call
- Interface maps remember containers other than web areas and toolbars between runs, and each handle keeps its own references into the tree
- `inspect` groups matches under their containers, and a waiting call skips notifications that leave the tree unchanged

### [03.1]-[ACCESSIBILITY]

[AccessibilityControl](../libs/swift/macos/AccessibilityControl) owns Accessibility elements, typed reads and writes, actions, notifications and hierarchy capture. [WindowServer](../libs/swift/macos/WindowServer) associates those elements with windows and owns display and Space operations. Automation keeps session references, input routing and action evidence. [Interface Inspector](../products/macos/inspector) uses the public Swift API directly. Rasad and Atelier share the automation path and run independently of the inspector.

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

- Use `try await window.values(\.title, \.position)` when both reads must succeed
- `observations` preserves a `Result` for each position, including repeated keys. A failure of the whole request still throws
- Writable bindings accept `assign:`. An unanswered write or action such as `try await button.press()` may already have taken effect
- Keep the `AnyCancellable` from `observe` for the subscription's lifetime
- Use `withNotifications` for a scoped stream. Its `registrations` map reports which notifications the application refused
- For a manually managed client, `close()` rejects new work and cancels queued requests. `await client.finish()` also waits for active calls
- Bound `hierarchy` by depth, nodes, attributes and collection size. The default mode reads each element separately
- Pass `allowing:` to exclude references before following them. Rejected references keep their slot as unresolved. Use `expanding:` to stop at a node while keeping its reading. Both options use protected, per-element reads
- `preferBulk` permits recovery through individual reads. `requireBulk` throws for unsupported requests and preserves errors in returned nodes
- Use `writeXML(to:content:)` with `.metadata` to omit user text. The default `.unprotected` uses both `.subrole` and `.containsProtectedContent`

### [03.2]-[INSPECTION]

The [inspect tool](../libs/typescript/ai/automation-tools/handlers/inspect.ts) sends point and hierarchy requests through [query](../libs/typescript/macos/automation/interface/query.ts). Choose a root with `in` or pick a point with `at`. This `inspection` starts at the target application and follows two levels of children for roles and titles.

```json
{
    "inspection": {
        "attributes": ["AXRole", "AXTitle"],
        "relationships": ["AXChildren"],
        "maxDepth": 2,
        "maxNodes": 40
    }
}
```

- Pass a returned `{ session, slot }` as `in` for another inspection, `of` for `view` or `at` for an action
- References belong to one application session. Inspect again after a restart or when the session evicts a slot
- Read `limits`, the `unbound` count and each attribute's `observation` before treating a missing child as absent
- A point inspection starts at depth zero with identity, help, geometry, enabled and focused state, and action descriptions. Other roots default to one level of children and identity fields
- Select `actions`, `actionDescriptions` or `parameterizedAttributes` in `inspection.details`. Use `allAttributes` there to discover the provider's attributes and omit `inspection.attributes`. A failed list or description carries its own error
- Use `maxArrayCount` to bound each collection. The returned `offset` and `count` describe its page start and reported total. An unresolved reference, an omitted item and a malformed value have different meanings
- To continue the root's children at index 20, pass `"arrayOffsets": { "AXChildren": 20 }` inside `inspection`
- Set `inspection.xml` to `metadata` or `unprotected` to receive a separate XML resource. The choice applies only to that resource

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
- `applications open` sets the target
- Attached applications are every unclaimed app a call names (`open`, single-app `list`, `close`, `diagnostics`)
- Attachments last for the handle's life, by bundle, through target changes, quits, crashes, and relaunches by any route
- Target instances and instances a running call holds use active observation, which registers the session's supported Accessibility notifications
- `act` and `inspect` use active observation on any instance they reach
- Active observation sets `AXManualAccessibility` in every application, as older Electron builds its page tree without accepting it, and passive observation clears it
- Web areas of Chromium that state no language are in its basic mode, which leaves out placeholders, headings, tables and marks. The session sets `AXEnhancedUserInterface` once, and the next read waits out `SessionPolicy.webContentDelay`
- Other attached instances use passive observation, which registers Accessibility notifications for window, sheet, and drawer creation, and for destroyed elements to see a dialog close
- Passive sessions read a window when the window server reports it, which is how they see a new dialog. Changes inside a window cause no read
- After each read a session rests for `SessionPolicy.observationRest` times as long as the read took (4 by default), so an app that never stops changing spends at most a fifth of its time answering. Steps and quits end the rest at once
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
- Background focus, chrome buttons, `Cmd+<key>`, and Chromium `contenteditable` route through `InputRoute.withActivation` or keyboard entry
- Extension-owned windows resolve to their remote input window through `inputWindow`. Chromium inputs can supply text through a text marker range when the ordinary value is unavailable
- `observe: ["pixels"]` checks for a drawing change in the element or window when visual feedback is the expected effect
- `accepted` records action acknowledgement. `posted` records the send and `delivered` confirms process receipt
- `inputDelivery` reports `posted` as a count, `processReceipt` and `uncertain` separately. A posted event with uncertain delivery stops subsequent input. Inspect the result before sending another step
- `change` and `value` report an observed result. Read the affected window or value when dispatch stops at `unanswered` or `unansweredMayHaveRun`
- `activate` brings an application forward. Observing `foreground` does so for the action and restores the previous front application

Input can stop before delivery when it would interfere with another action.

| [INDEX] | [REASON]             | [REFUSES]                                      | [NEXT_CALL]                     |
| :-----: | :------------------- | :--------------------------------------------- | :------------------------------ |
|  [01]   | `startsWindowDrag`   | Press on a draggable background or window edge | Set the frame or name a control |
|  [02]   | `hardwareButtonHeld` | Press while the user holds a pointer button    | Retry after release             |
|  [03]   | `foregroundRequired` | Access to a background application’s menu bar  | `act` observing `foreground`    |

Steps on a background application keep it there through the permitted front list of LaunchServices, which holds every other application while the step runs:
- An application the list leaves out cannot come forward by click, Dock or ⌘Tab, so no hold outlasts `SessionPolicy.foregroundHoldLimit` (30 seconds by default)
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
4. `registry.ts` in `libs/typescript/ai/mcp` queues notices on the handle, and `run-tool-call.ts` drains them to the next shared-handle call that answers

## [08]-[CHANGES]

Changes go to the behavior's owner, and behavior both products share stays in `libs/`:
- Accessibility bindings, notifications and hierarchy capture -> `libs/swift/macos/AccessibilityControl`
- Window association, displays and Spaces -> `libs/swift/macos/WindowServer`
- Session references, input routing and captures -> `libs/swift/macos/Automation`
- Tool behavior or text -> `libs/typescript/ai/automation-tools`
- Which events become notices -> `notices.ts` in `libs/typescript/ai/automation-tools`
- When notices reach an agent -> `libs/typescript/ai/mcp/run-tool-call.ts`
- New request field -> Swift request in `AutomationServer.swift`, TypeScript request in `rpcs.ts`, and the tool, in one commit
- Failure reasons pair a case in `AutomationError.swift` with a `SEVERITY` row of the same name in `errors.ts` and a next call in `tools.ts`
- Adobe behavior every application shares -> `products/apps/adobe/atelier/server`
- Behavior of one Adobe application -> `<Application>` or `<Application>Product` in `libs/typescript/adobe/applications`
