# [AUTOMATION]

Rasad and Atelier let agents drive Mac applications in the background, without taking focus from the person.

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
    agent(["Claude Code agent"])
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
6. Tool returns a typed structured result without internal locators or empty default fields, with captures as image blocks

Swift also pushes a stream the Node server keeps current: installed applications, running instances, application events, interface observations, and login session. Node reads host memory, thermal, and system load pressure directly through `@rasm/darwin/host`.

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
- `Automation/Session/ApplicationSession.swift` tracks one instance's windows, dialogs, controls, status, and exit
- `Automation/Session/SessionLifecycle.swift` quits instances
- `Automation/Session/SessionRegistry.swift` holds every session, watches crash and hang report folders, and builds pushed running-app state
- `Automation/Actions/ActionStep.swift`, `ActionPlanner.swift`, and `ActionRunner.swift` decode, plan, run, and verify steps
- `Automation/Actions/StepExecution.swift` delivers each step once on one route, and its `PressSurface` judges where a press would start a window drag or resize
- `Automation/Input/InputRoute.swift` posts input to one window, the one a step aims at or the one its focused element is drawn in, bounded by `from` and `through`
- `Automation/Session/Standing.swift` reads pointer, front and key-focus process, and window order around each step, and repairs or names what the step disturbed
- `Automation/Session/ForegroundGrant.swift` brings an application in front only on a `ForegroundConsent`, which `activate` and a step observing `foreground` state
- `Automation/Interface/InterfaceTree.swift` builds interface tree records from batched concurrent Accessibility reads
- `Automation/Session/MenuNavigation.swift` reaches menu items and leaves opened panels, popovers, and dialogs shown
- `Automation/Session/InstanceEvent.swift` lists every event a session can send
- `WindowServer/Session/ServerConnection.swift` streams window and responsiveness events used by the session registry

## [04]-[TYPESCRIPT_LIBRARIES]

TypeScript holds the protocol and the tools:

| [INDEX] | [PACKAGE]                | [FOLDER]                              | [HOLDS]                                                        |
| :-----: | :----------------------- | :------------------------------------ | :------------------------------------------------------------- |
|  [01]   | `@rasm/macos-automation` | `libs/typescript/macos/automation`    | Swift client, protocol schemas, catalog, map, and descriptions |
|  [02]   | `@rasm/darwin`           | `libs/typescript/macos/darwin`        | Core Foundation, launchd, log, host, keychain, processes       |
|  [03]   | `@rasm/mcp`              | `libs/typescript/ai/mcp`              | MCP server: handles, notices, early answers, stored state      |
|  [04]   | `@rasm/automation-tools` | `libs/typescript/ai/automation-tools` | Application tools and product hooks                            |

Key files in `libs/typescript/macos/automation`:
- `client.node.ts` (`AutomationClient`) lists every request the Swift server answers and keeps pushed state
- `errors.ts` (`AutomationError.Stated`, `Foreign`, `Thrown`, `Result`) decodes Swift `$error` envelopes, `SearchError`, and causes
- `action.ts`, `capture.ts`, `application/{event,installation,instance}.ts`, and `interface/element.ts` declare Swift protocol schemas
- `application/catalog.node.ts` (`ApplicationCatalog`) lists installed applications a server offers and resolves a name to one
- `interface/description.ts` defines plug-in interface description schemas and RPC groups, merges toolbar sources, and composes the tree
- `interface/map.node.ts` (`InterfaceMap`) remembers each application's containers other than web areas and toolbars between runs

Key files in `libs/typescript/ai/mcp`:
- `server.ts` (`Server`) gives every tool call a handle, holds notices per handle, and returns calls early after `answer-within` (50s default)
- `handle-store.node.ts` (`HandleStore`) saves handle state to `handles.sqlite`, so a server restart keeps it
- `protocol/tool-call.ts` (`ToolCall`) registers toolkits with validation, structured results, parameter paths, progress, and content blocks
- `protocol/peer-tools.ts` (`PeerTools`) defines the peer RPC group for forwarding tool calls to connected plug-ins
- `resource.ts` (`Resource`) registers schema-backed static and templated resources with change tracking
- `client/upstream.ts` (`Upstream`) forwards external MCP servers and peer plug-ins, which Atelier uses for Adobe's native servers and UXP plug-ins
- `cli.node.ts` (`Cli`) starts the server over Streamable HTTP or stdio and reads its settings
- `client/server-config.node.ts` (`ServerConfig`) reads `.mcp.json` server entries and resolves configured server URLs

Key files in `libs/typescript/ai/automation-tools`:
- `tools.ts` (`Tools`) defines each tool, and `handlers/` holds one handler file per tool, named for it
- `target.ts` (`Target`) holds target, attached applications, and departed instance IDs, and `Watches` holds one watch per attached instance
- `handle/notices.ts` (`Notices`) turns application events into notices for each handle
- `handle/interface-index.ts` (`InterfaceIndex`) holds each handle's last read, expands unread menu paths, resolves references, and searches the map
- `toolkit.ts` (`AutomationTools`) bundles tools and product hooks (`script`, `render`, `logs`, `source`); `view` exposes an object only with `render`

## [05]-[PRODUCTS]

Products hold what one product knows:

| [INDEX] | [FILE]                                      | [HOLDS]                                                   |
| :-----: | :------------------------------------------ | :-------------------------------------------------------- |
|  [01]   | `products/macos/rasad/Rasad.swift`          | One line calling `AutomationServer.main()`                |
|  [02]   | `products/macos/rasad/server/main.ts`       | Server name, instructions, and the tools with no extras   |
|  [03]   | `products/apps/adobe/atelier/Atelier.swift` | Entry point reading Adobe's cached scripting dictionaries |
|  [04]   | `.../atelier/server/main.ts`                | Tools with Adobe hooks and plugin links                   |
|  [05]   | `.../atelier/server/script-runner.ts`       | Script runtimes per Adobe application                     |
|  [06]   | `.../atelier/server/app-servers.ts`         | Adobe applications' own MCP servers                       |
|  [07]   | `.../atelier/server/declarations.ts`        | Type declarations scripts are checked against             |
|  [08]   | `.../atelier/server/applications.ts`        | Adobe listing, logs, and toolbars                         |
|  [09]   | `server/vite.config.ts` of each product     | Server bundle build, Atelier's copying `tsc` into the app |

Claims decide which server drives an application:
- Atelier's `Info.plist` states `AutomationServerClaim` with prefix `com.adobe.`
- Atelier drives only claimed applications
- Rasad lists claimed applications as `driven by atelier` and refuses to open them

## [06]-[HANDLES]

Handles keep each agent's state apart:
- First call without a `handle` gets a new one, each successful result names it, and later calls pass it back
- Handles hold target, attached applications, departed instance IDs, interface reads, and waiting notices
- Server restarts keep target, attached applications, departed instance IDs, and waiting notices, and drop interface reads
- Attached instances that exit during a server restart report their exit once it is back, and `applications open` accepts their IDs
- Handles live while a tool call holds them and empty one idle hour after the last (`retention` setting), so a crashed session's state goes
- Calls passing an emptied handle restart it under the same id, and the next result names `applications open`
- Calls past `answer-within`, or whose app prompts, hangs, or exits, answer with `early` naming the call, its result following as a `finished` notice
- Results lead with the notices that arrived since the last call, and a failed call answers one JSON block with `failure`, `handle`, and `notices`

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

| [INDEX] | [APPLICATION]        | [NOTICES]                                                                                  |
| :-----: | :------------------- | :----------------------------------------------------------------------------------------- |
|  [01]   | Target               | Everything: windows, dialogs, hides, announcements, exits                                  |
|  [02]   | Attached, not target | Windows and dialogs with text and buttons, consent prompts, hangs and their reports, exits |
|  [03]   | Not attached         | Nothing                                                                                    |

Dialogs in an attached application other than the target name `applications open <application>` as their answer, as `act` reaches only the target. Applications no call has ever named reach no agent, so an agent working in an application launched elsewhere (a script, a test, another MCP server) names it once through `applications`.

## [08]-[STEPS]

`act` delivers each step once, to the target where it stands behind other applications:
- Pointer and key input posts to the target's process on one route, leaving the pointer and the front application as the person has them
- Steps without proof answer `noChangeSeen` or `unansweredMayHaveRun` and are never delivered again, as missing proof leaves delivery unknown
- Proof waits for the target's receipt of the posted events, then `inputTiming.settle` for an interface change
- Targets come in front only for `applications open` with `activate` and for an `act` observing `foreground`, which puts the earlier front application back

Three reasons refuse input before it is posted, and each names its next call:

| [INDEX] | [REASON]             | [REFUSES]                                                                        | [NEXT_CALL]                                          |
| :-----: | :------------------- | :------------------------------------------------------------------------------- | :--------------------------------------------------- |
|  [01]   | `startsWindowDrag`   | Press on a title bar, toolbar background, or window edge that no control answers | `press` with `to` a frame, or a control by reference |
|  [02]   | `hardwareButtonHeld` | Press while the person holds a pointer button, whose drag it would join          | Same step again                                      |
|  [03]   | `foregroundRequired` | Menu bar of an application behind, which opens for the front application alone   | `act` observing `foreground`                         |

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

Events travel four steps:
1. `ApplicationSession` turns Accessibility, window server, process, and report folder changes into an `InstanceEvent`
2. Swift pushes the event, and `client.node.ts` publishes it as `changes`
3. `handle/notices.ts` decides for each handle whether the event becomes a notice
4. `server.ts` stores the notice on the handle for its next result

## [10]-[CHANGES]

Each kind of change has one place:
- Behavior both products need -> `libs/`, never a product folder
- Reads, inputs, and captures -> `libs/swift/macos/Automation`
- Tool behavior or text -> `libs/typescript/ai/automation-tools`
- Which events become notices -> `handle/notices.ts`, and when notices reach an agent -> `libs/typescript/ai/mcp/server.ts`
- New request field -> Swift request in `AutomationServer.swift`, TypeScript request in `client.node.ts`, and the tool, in one commit
- New failure reason -> case and suggestion in `AutomationError.swift`, `ACTIONABLE` row in `errors.ts`, and its next call in `tools.ts`, in one commit
- Adobe-only behavior -> `products/apps/adobe/atelier/server`
