# [AUTOMATION]

Rasad and Atelier read and drive macOS applications through Accessibility actions, application scripting, and process-targeted input.

## [01]-[PARTS]

Products sit on one set of libraries:

| [INDEX] | [PART]  | [WHAT_IT_IS]                                                    | [FOLDER]                                |
| :-----: | :------ | :-------------------------------------------------------------- | :-------------------------------------- |
|  [01]   | Rasad   | MCP server driving every Mac application no other server claims | `products/macos/rasad`                  |
|  [02]   | Atelier | Same MCP server for Adobe applications, with Adobe tools added  | `products/apps/adobe/atelier`           |
|  [03]   | Libs    | Every piece of logic the products share                         | `libs/swift/macos`, `libs/typescript/…` |

Rasad and Atelier are one program built twice: each product supplies its entry point, name, claimed applications, and extras, and the libraries do the rest. A fix in a library reaches both products at their next install.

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

Startup:
1. Opening the app from Applications registers launch agent `<bundle identifier>.server` on the port its plugin `.mcp.json` URL names
2. `launchd` holds the port and starts `Contents/Helpers/<product> Server`, the Node server built from the product's `server/main.ts`
3. Node server starts the app executable as a child process with piped stdin
4. Executable sees a pipe or socket on stdin and serves requests (`AutomationServer.main`) in place of registering the agent again

One tool call:
1. Agent calls a tool, for example `act`, over MCP
2. Tool code in `libs/typescript/ai/automation-tools` decides what to do
3. Tool sends a request to the Swift server through `libs/typescript/macos/automation/client.node.ts`
4. `AutomationRequest` in `libs/swift/macos/Automation/Server/AutomationServer.swift` decodes and dispatches the request
5. `Automation` reads or drives the application and replies
6. Tool returns structured results omitting locators, element tags, and empty defaults, flattening plain labels and scalars, captures as image blocks

Swift pushes a stream Node keeps current: installed applications, running instances, application events, interface observations, and login session. Node reads host memory, thermal, and system load pressure directly through `@rasm/darwin/host`.

## [03]-[SWIFT_LIBRARIES]

`libs/swift/macos` holds the Swift server and its macOS calls.

| [INDEX] | [FOLDER]                   | [HOLDS]                                                                              |
| :-----: | :------------------------- | :----------------------------------------------------------------------------------- |
|  [01]   | `Automation/Actions`       | Action step decoding, route planning, execution, and read-back verification          |
|  [02]   | `Automation/Input`         | Layout-aware keys, Unicode text, pointer and scroll events, and delivery routes      |
|  [03]   | `Automation/Interface`     | Interface tree, locators, pointer placement, and `InterfaceSnapshot` records         |
|  [04]   | `Automation/ScreenCapture` | Screenshots, recordings, and Vision text, barcode, and table recognition             |
|  [05]   | `Automation/Session`       | Instance sessions, launches, quits, events, pasteboard, and foreground grants        |
|  [06]   | `Automation/Server`        | Server entry point and request dispatch                                              |
|  [07]   | `Applications`             | Installations, running instances, and launches                                       |
|  [08]   | `Applications/AppleEvents` | Apple Events, scripting dictionaries, and Automation consent                         |
|  [09]   | `Applications/Trust`       | Code signatures, requirements, Keychain items, and quarantine                        |
|  [10]   | `DarwinExports`            | Native C exports including Vision document recognition                               |
|  [11]   | `Hosting/Launchd`          | Launchd property lists and `SMAppService` registration of bundled agents and daemons |
|  [12]   | `WindowServer`             | Accessibility elements and attributes, window events, and capture                    |
|  [13]   | `Privacy`                  | System privacy grants including Accessibility, Screen Recording, and Post Event      |
|  [14]   | `MacOSSPI`                 | Private macOS declarations used by `WindowServer`                                    |

- `Automation/AutomationError.swift` defines each action's typed failure, and undelivered input keeps every attempted route and failure in order
- `libs/swift/serialization/Encoding` owns `DomainError` and `ModuleError`, and `EncodedResult` wraps failures in `$error`
- `EncodedError` can hoist an encodable cause (`SearchError` from `libs/swift/text/Search`)
- `Encoding` supplies `@TaggedCodable` and `@TaggedEncodable`, which use `_tag` by default, and `JSONLines`, which frames newline-delimited JSON
- `JSONRPC.Server` serves framed requests through a supplied transport and returns single values or streamed chunks
- `Automation/Session/ApplicationSession.swift` tracks one instance's windows, dialogs, controls, status, and exit, serializing reconciling turns
- `Automation/Session/SessionTracking.swift` exposes `quiescence()` to wait out post-action notifications and preempts parent walks when sheets open
- `Automation/Session/SessionLifecycle.swift` observes lifetime, enables manual Accessibility once launched, and quits instances
- `Automation/Session/SessionRegistry.swift` holds every session, watches crash and hang report folders, and builds pushed running-app state
- `Automation/Actions/ActionStep.swift`, `ActionPlanner.swift`, and `ActionRunner.swift` decode, plan, run, and verify steps
- `ActionExecution.swift` prepares each step and `ActionDelivery.swift` routes input. `ActionConfirmation.swift` owns quiescence and readback
- `InputPlanning.swift` identifies the pressed window surface for drags and resizes
- `Automation/Input/InputRoute.swift` posts authenticated events within `from` and `through` bounds, using `withActivation` for background focus
- `Automation/Session/Standing.swift` records changes to pointer, front application, key focus, and window order during a step
- `Automation/Session/ForegroundGrant.swift` grants foreground access when a caller requests `activate` or observes `foreground`
- `Automation/Interface/InterfaceTree.swift` builds trees from batched Accessibility reads, naming menus by opener and marking unshown menus `closed`
- `Automation/Session/MenuNavigation.swift` reaches menu items and leaves opened panels, popovers, and dialogs shown
- `Automation/Session/InstanceEvent.swift` lists every event a session can send
- `WindowServer/Session/ServerConnection.swift` streams window and responsiveness events, defines `FrontOptions`, and sends `postWindowActivation`
- `WindowServer/Accessibility/ProcessAXWorker.swift` gates concurrent Accessibility IPC by priority and batches calls through `accessBatch`
- `WindowServer/Accessibility/AccessibilityElement.swift` scopes reads by role in `AXElementRequest` and caches absent attributes in `AXElementFacts`

## [04]-[TYPESCRIPT_LIBRARIES]

TypeScript holds the protocol and the tools:

| [INDEX] | [PACKAGE]                | [FOLDER]                              | [HOLDS]                                                        |
| :-----: | :----------------------- | :------------------------------------ | :------------------------------------------------------------- |
|  [01]   | `@rasm/macos-automation` | `libs/typescript/macos/automation`    | Swift client, protocol schemas, catalog, map, and descriptions |
|  [02]   | `@rasm/darwin`           | `libs/typescript/macos/darwin`        | Core Foundation, launchd, log, host, keychain, processes       |
|  [03]   | `@rasm/mcp`              | `libs/typescript/ai/mcp`              | MCP server: handles, notices, early answers, stored state      |
|  [04]   | `@rasm/automation-tools` | `libs/typescript/ai/automation-tools` | Application tools and product hooks                            |

Files in `libs/typescript/macos/automation`:
- `client.node.ts` (`AutomationClient`) lists every request the Swift server answers and keeps pushed state
- `errors.ts` (`AutomationError.Stated`, `Foreign`, `Thrown`, `Result`) decodes Swift `$error` envelopes, `SearchError`, and causes
- `action.ts`, `capture.ts`, `application/{event,installation,instance}.ts`, and `interface/element.ts` declare Swift protocol schemas
- `application/catalog.node.ts` (`ApplicationCatalog`) lists installed applications a server offers and resolves a name to one
- `interface/description.ts` defines plug-in interface description schemas and RPC groups, merges toolbar sources, and composes the tree
- `interface/map.node.ts` (`InterfaceMap`) remembers each application's containers other than web areas and toolbars between runs

Files in `libs/typescript/ai/mcp`:
- `server.ts` (`Server`) issues handles on first call or expiry, drains notices per handle, and answers early after `answer-within` (50s default)
- `handle-store.node.ts` (`HandleStore`) saves handle state to `handles.sqlite`, so a server restart keeps it
- `protocol/tool-call.ts` (`ToolCall`) registers toolkits with validation, structured results, parameter paths, progress, and content blocks
- `protocol/peer-tools.ts` (`PeerTools`) defines the peer RPC group for forwarding tool calls to connected plug-ins
- `resource.ts` (`Resource`) registers schema-backed static and templated resources with change tracking
- `client/upstream.ts` (`Upstream`) forwards external MCP servers and peer plug-ins, which Atelier uses for Adobe's native servers and UXP plug-ins
- `cli.node.ts` (`Cli`) runs servers over Streamable HTTP or stdio with Node runtime teardown and reads settings
- `client/server-config.node.ts` (`ServerConfig`) reads `.mcp.json` server entries and resolves configured server URLs

Files in `libs/typescript/ai/automation-tools`:
- `tools.ts` (`Tools`) defines each tool (`view` exposes `object` only with `render`), and `handlers/` holds one handler file per tool
- `target.ts` (`Target`) holds target, attached applications, and departed instance IDs, and `Watches` holds one watch per attached instance
- `handle/notices.ts` (`Notices`) turns application events into per-handle notices holding application, instance, change, and stall time
- `handle/interface-index.ts` (`InterfaceIndex`) holds last reads, batch-interns remembered refs, expands unread or empty menus, and resolves refs
- `handlers/inspect.ts` groups remembered matches under container paths with interned refs, and `wait` skips unchanged wakes until a tree changes
- `toolkit.ts` (`AutomationTools`) serves darwin, launchd, and bundle layers with tools and hooks (`script`, `render`, `logs`, `source`)

## [05]-[PRODUCTS]

Products hold what one product knows:

| [INDEX] | [FILE]                                      | [HOLDS]                                                              |
| :-----: | :------------------------------------------ | :------------------------------------------------------------------- |
|  [01]   | `products/macos/rasad/Rasad.swift`          | One line calling `AutomationServer.main()`                           |
|  [02]   | `products/macos/rasad/server/main.ts`       | Manifest, instructions, and `Cli.run(AutomationTools.serve(...))`    |
|  [03]   | `products/apps/adobe/atelier/Atelier.swift` | Entry point reading Adobe's cached scripting dictionaries            |
|  [04]   | `.../atelier/server/main.ts`                | Adobe hooks, plugin links, and `Cli.run(AutomationTools.serve(...))` |
|  [05]   | `.../atelier/server/script-runner.ts`       | Script runtimes per Adobe application                                |
|  [06]   | `.../atelier/server/app-servers.ts`         | Adobe applications' own MCP servers                                  |
|  [07]   | `.../atelier/server/declarations.ts`        | Type declarations scripts are checked against                        |
|  [08]   | `.../atelier/server/applications.ts`        | Adobe listing, logs, and toolbars                                    |
|  [09]   | `server/vite.config.ts` of each product     | Server bundle build, Atelier's copying `tsc` into the app            |

Claims decide which server drives an application:
- Atelier's `Info.plist` states `AutomationServerClaim` with prefix `com.adobe.`
- Atelier drives only claimed applications
- Rasad lists claimed applications as `driven by atelier` and refuses to open them

## [06]-[HANDLES]

Handles keep each agent's state apart:
- First call without a `handle` issues one; results emit `handle` only when issued or reissued after expiry, and later calls pass it back
- Handles hold target, attached applications, departed instance IDs, interface reads, interned refs, and waiting notices
- Server restarts keep target, attached applications, departed instance IDs, and waiting notices, and drop interface reads and interned refs
- Attached instances that exit during a server restart report their exit once it is back, and `applications open` accepts their IDs
- Handles live while a tool call holds them and empty one idle hour after the last (`retention` setting), so a crashed session's state goes
- Calls passing an emptied handle restart it under the same id, and the next result names `applications open`
- Calls past `answer-within`, or whose app prompts, hangs, or exits, answer with `early` naming the call, its result following as a `finished` notice
- Shared-handle answers drain queued notices before their result, and failed calls return one JSON block with `failure`, `handle`, and `notices`

## [07]-[TARGET_AND_ATTACHMENT]

Target and attachment decide what an agent hears.

- Target is the app `inspect`, `clipboard`, `act`, `execute_script`, and `view` act on. `view` of a document captures every application showing it
- `view` of `all` without a target captures every display, menu bar and Dock included
- `applications open` sets the target
- Attached applications are every unclaimed app a call names (`open`, single-app `list`, `close`, `diagnostics`)
- Attachments last for the handle's life, by bundle, through target changes, quits, crashes, and relaunches by any route
- Target instances and instances a running call holds use active observation, which registers the session's supported Accessibility notifications
- `act` and `inspect` use active observation on any instance they reach
- Other attached instances use passive observation, which registers Accessibility notifications for window, sheet, and drawer creation
- Passive sessions read a window when the window server reports it, which is how they see a new dialog
- `Watches` in `target.ts` holds one watch per attached running instance, switches its mode as handles change, and releases it when unattached
- Failed watches reach every handle attaching the instance as a notice

What each kind of application reports:

| [INDEX] | [APPLICATION]        | [NOTICES]                                                                                                   |
| :-----: | :------------------- | :---------------------------------------------------------------------------------------------------------- |
|  [01]   | Target               | Everything: windows, dialogs, hides, announcements, exits                                                   |
|  [02]   | Attached, not target | Window and dialog openings with text and buttons, closures, consent prompts, hangs and their reports, exits |
|  [03]   | Not attached         | Nothing                                                                                                     |

Dialogs in an attached application other than the target name `applications open <application>` as their answer, as `act` reaches only the target. Applications no call has ever named reach no agent, so an agent working in an application launched elsewhere (a script, a test, another MCP server) names it once through `applications`.

## [08]-[STEPS]

`act` sends a step to the selected application and returns the evidence it received:
- Select an Accessibility action when available. For canvas input, pass the `image` ID returned by `view` as `space`. Use `in` to select a window
- `act`, `view` rectangles, and `inspect` point queries share the same pixel transform. Set `space: "screen"` for absolute screen points
- Image points fail with `StaleImage` once their window moves, resizes, or closes, and an omitted `space` takes the window's latest image
- `inspect` with `at: [x, y]` reports role, attributes, and actions of the Accessibility hit, and `act` takes its session reference
- Set `through: "window"` to exclude temporary window promotion. Set `from: "focused"` to request it when the target needs local focus
- Background focus, chrome buttons, `Cmd+<key>`, and Chromium `contenteditable` route through `InputRoute.withActivation` or keyboard entry
- Extension-owned windows resolve to their remote input window through `inputWindow`, and Chromium inputs fall back to `textViaMarkers()` on read-back
- `observe: ["pixels"]` checks for a drawing change in the element or window when visual feedback is the expected effect
- `accepted` records action acknowledgement. `posted` records the send and `delivered` confirms process receipt
- `change` and `value` report an observed result. Read the affected window or value when dispatch stops at `unanswered` or `unansweredMayHaveRun`
- `activate` brings an application forward. Observing `foreground` does so for the action and restores the previous front application

Input can stop before delivery when it would interfere with another action.

| [INDEX] | [REASON]             | [REFUSES]                                      | [NEXT_CALL]                     |
| :-----: | :------------------- | :--------------------------------------------- | :------------------------------ |
|  [01]   | `startsWindowDrag`   | Press on a draggable background or window edge | Set the frame or name a control |
|  [02]   | `hardwareButtonHeld` | Press while the user holds a pointer button    | Retry after release             |
|  [03]   | `foregroundRequired` | Access to a background application’s menu bar  | `act` observing `foreground`    |

`ActionRunner` reads a `Standing` before and after each step, and `disturbed` in its outcome lists each invariant the step broke:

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

## [09]-[EVENTS]

Event stages:
1. `ApplicationSession` turns Accessibility, window server, process, and report folder changes into an `InstanceEvent`
2. Swift pushes each event, and `client.node.ts` publishes it on `changes`
3. `handle/notices.ts` filters events per handle into notices without `sequence` or `at`, while `inspect` and `act` return each event's `change`
4. `server.ts` queues notices on the handle and drains them to the next shared-handle call that answers

## [10]-[CHANGES]

Each kind of change has one place:
- Behavior both products need -> `libs/`, never a product folder
- Reads, inputs, and captures -> `libs/swift/macos/Automation`
- Tool behavior or text -> `libs/typescript/ai/automation-tools`
- Which events become notices -> `handle/notices.ts`, and when notices reach an agent -> `libs/typescript/ai/mcp/server.ts`
- New request field -> Swift request in `AutomationServer.swift`, TypeScript request in `client.node.ts`, and the tool, in one commit
- Failure reasons pair a case in `AutomationError.swift` with an `ACTIONABLE` suggestion in `errors.ts` and a next call in `tools.ts`
- Adobe-only behavior -> `products/apps/adobe/atelier/server`
