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
1. Opening the app from Applications registers its launch agent (`app.rasm.rasad.server` port 7491, `app.rasm.atelier.server` port 7490)
2. `launchd` holds the port and starts `Contents/Helpers/server`, the Node server built from the product's `server/main.ts`
3. Node server starts the app executable as a child process with piped stdin
4. Executable sees a pipe or socket on stdin and serves requests (`AutomationServer.main`) in place of registering the agent again

One tool call:
1. Agent calls a tool, for example `act`, over MCP
2. Tool code in `libs/typescript/ai/automation-tools` decides what to do
3. Tool sends a request to the Swift server through `libs/typescript/macos/automation/client.node.ts`
4. `libs/swift/macos/Automation/Server/AutomationServer.swift` maps the request to the `Automation` module
5. `Automation` reads or drives the application and replies
6. Tool returns the reply as a typed structured result, with captures as image blocks

Swift also pushes a stream the Node server keeps current: installed applications, running instances, application events, interface observations, and login session. Node reads host memory, thermal, and system load pressure directly through `@rasm/darwin/host`.

## [03]-[SWIFT_LIBRARIES]

`libs/swift/macos` holds the Swift server and its macOS calls:

| [INDEX] | [FOLDER]                   | [HOLDS]                                                                                     |
| :-----: | :------------------------- | :------------------------------------------------------------------------------------------ |
|  [01]   | `Automation/Accessibility` | Accessibility element bridging and attribute value decoding                                 |
|  [02]   | `Automation/Actions`       | Action step decoding, route planning, execution, and read-back verification                 |
|  [03]   | `Automation/Input`         | Keystrokes from the active keyboard layout, Unicode text, pointer paths, and event delivery |
|  [04]   | `Automation/Interface`     | Interface tree, locators, pointer placement, `InterfaceSnapshot` records                    |
|  [05]   | `Automation/ScreenCapture` | Screenshots, recordings, and Vision text, barcode, and table recognition                    |
|  [06]   | `Automation/Session`       | One session per running instance, registry, quit flows, launches, events, and pasteboard    |
|  [07]   | `Automation/WindowServer`  | Window changes and hangs of every application, `ForegroundGrant` holds                      |
|  [08]   | `Automation/Server`        | Entry point and request table (`AutomationServer.swift`)                                    |
|  [09]   | `AppleEvents`              | Apple Events, scripting dictionaries, Automation consent                                    |
|  [10]   | `Applications`             | Installations, running instances, launches, pasteboard, and update checks                   |
|  [11]   | `CodeSigning`              | Static and running code signature inspection and requirement checks                         |
|  [12]   | `DocumentRecognition`      | Vision document recognition (`RecognizedDocument`) encoded via `FiniteFloatEncoder`         |
|  [13]   | `Keychain`                 | Keychain item queries and storage                                                           |
|  [14]   | `Launchd`                  | Launchd property lists and `SMAppService` registration of bundled agents and daemons        |
|  [15]   | `Privacy`                  | Privacy grants (Accessibility, Screen Recording, Post Event)                                |
|  [16]   | `SPI`                      | Private declarations, one submodule per exporting image, SkyLight and TCC linked            |

Key files and shared Swift modules (`libs/swift/data/Encoding`, `libs/swift/network/RPC`, `Package.swift`):
- `Automation/AutomationReason.swift` defines `AutomationReason` (`@CasePathable @ErrorReason`), thrown as `DomainError<AutomationReason>` and encoded with `SearchError`
- `Errors` holds `DomainError`, `ModuleError`, and `SearchError`, every `ModuleError` encoding its `cause` chain to depth `2`
- `Encoding` holds `EncodedResult` (`$error` envelope), `EncodedError` (any error, hoisting a `SearchError` cause by default), and `FiniteFloatEncoder`
- `Encoding` `@TaggedCodable` codes an enum under its `_tag` key, `tag:` and `cases:` renaming both; `JSONLines` builds every configured JSON coder and streams newline-delimited JSON
- `RPCServer.serve` reads standard input through `DispatchIO.chunks(on:)` via `JSONLines.chunks` and emits `Response.{value,stream,chunks}` (`ChunkValues`)
- `Automation/Session/ApplicationSession.swift` watches one instance's windows, dialogs, controls, status, and exit; `SessionQuit.swift` quits
- `Automation/Session/SessionRegistry.swift` holds every session, watches crash and hang report folders, and builds pushed running-app state
- `Automation/Actions/ActionStep.swift`, `ActionPlanner.swift`, and `ActionRunner.swift` decode, plan, run, and verify steps on an instance
- `Automation/Interface/InterfaceTree.swift` reads Accessibility containers, controls, and options into interface tree records
- `Automation/Session/InstanceEvent.swift` lists every event a session can send
- `Automation/WindowServer/WindowConnection.swift` reports window creation, closing, moves, order, and hangs for every application on screen
- `Package.swift` defines `AutomationTests` (`tests/libs/swift/macos/Automation`, including `ProtocolTests.swift`), `EncodingTests`, and `RPCTests`

## [04]-[TYPESCRIPT_LIBRARIES]

TypeScript holds the protocol and the tools:

| [INDEX] | [PACKAGE]                | [FOLDER]                              | [HOLDS]                                                        |
| :-----: | :----------------------- | :------------------------------------ | :------------------------------------------------------------- |
|  [01]   | `@rasm/macos-automation` | `libs/typescript/macos/automation`    | Swift client, protocol schemas, catalog, map, and descriptions |
|  [02]   | `@rasm/darwin`           | `libs/typescript/macos/darwin`        | Core Foundation, launchd, log, host, keychain, processes       |
|  [03]   | `@rasm/mcp`              | `libs/typescript/ai/mcp`              | MCP server: handles, notices, early answers, stored state      |
|  [04]   | `@rasm/automation-tools` | `libs/typescript/ai/automation-tools` | Six application tools (listed below)                           |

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
- `target.ts` (`Target`) holds each handle's target and attached applications, and `Watches` holds one watch per attached running instance
- `handle/notices.ts` (`Notices`) turns application events into notices for each handle
- `handle/interface-index.ts` (`InterfaceIndex`) holds each handle's last interface read, resolves references and label paths, and searches the map
- `toolkit.ts` (`AutomationTools`) bundles tools and product hooks (`script`, `render`, `logs`, `source`); `view` exposes an object only with `render`

## [05]-[PRODUCTS]

Products hold what one product knows:

| [INDEX] | [FILE]                                      | [HOLDS]                                                     |
| :-----: | :------------------------------------------ | :---------------------------------------------------------- |
|  [01]   | `products/macos/rasad/Rasad.swift`          | One line calling `AutomationServer.main()`                  |
|  [02]   | `products/macos/rasad/server/main.ts`       | Server name, instructions, and the six tools with no extras |
|  [03]   | `products/apps/adobe/atelier/Atelier.swift` | Entry point reading Adobe's cached scripting dictionaries   |
|  [04]   | `.../atelier/server/main.ts`                | Six tools with Adobe hooks and plugin links                 |
|  [05]   | `.../atelier/server/script-runner.ts`       | Script runtimes per Adobe application                       |
|  [06]   | `.../atelier/server/app-servers.ts`         | Adobe applications' own MCP servers                         |
|  [07]   | `.../atelier/server/declarations.ts`        | Type declarations scripts are checked against               |
|  [08]   | `.../atelier/server/applications.ts`        | Adobe listing, logs, and toolbars                           |
|  [09]   | `server/vite.config.ts` of each product     | Server bundle build, Atelier's copying `tsc` into the app   |

Claims decide which server drives an application:
- Atelier's `Info.plist` states `AutomationServerClaim` with prefix `com.adobe.`
- Atelier drives only claimed applications
- Rasad lists claimed applications as `driven by atelier` and refuses to open them

## [06]-[HANDLES]

Handles keep each agent's state apart:
- First call without a `handle` gets a new one, and later calls pass it back
- Handles hold the target, the attached applications, interface reads, and waiting notices
- Server restarts keep the target, the attached applications, and waiting notices, and drop interface reads
- Attached instances that exit while the server restarts report their exit once it is back
- Handles live while a tool call holds them and expire one idle hour after the last (`retention` setting), so a crashed session's handle goes
- Calls past `answer-within`, or whose app prompts, hangs, or exits, answer with `early` naming the call, its result following as a `finished` notice
- Results lead with the notices that arrived since the last call

## [07]-[TARGET_AND_ATTACHMENT]

Target and attachment decide what an agent hears:
- Target is the app `inspect`, `act`, `execute_script`, and `view` act on; `view` of a document captures every application showing it
- `view` of `all` without a target captures every display, menu bar and Dock included
- `applications open` sets the target
- Attached applications are every unclaimed app a call names (`open`, single-app `list`, `close`, `diagnostics`)
- Attachments last for the handle's life, by bundle, through target changes, quits, crashes, and relaunches by any route
- Target instances and instances a running call holds use active observation mode: their session registers the full set of Accessibility notifications
- `act` and `inspect` use active observation on any instance they reach
- Other attached instances use passive observation mode: their session registers only window, sheet, and drawer creation, so it stays cheap while idle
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

## [08]-[EVENTS]

Events travel four steps:
1. `ApplicationSession` turns Accessibility, window server, process, and report folder changes into an `InstanceEvent`
2. Swift pushes the event, and `client.node.ts` publishes it as `changes`
3. `handle/notices.ts` decides for each handle whether the event becomes a notice
4. `server.ts` stores the notice on the handle for its next result

## [09]-[CHANGES]

Each kind of change has one place:
- Behavior both products need -> `libs/`, never a product folder
- Reads, inputs, and captures -> `libs/swift/macos/Automation`
- Tool behavior or text -> `libs/typescript/ai/automation-tools`
- Which events become notices -> `handle/notices.ts`, and when notices reach an agent -> `libs/typescript/ai/mcp/server.ts`
- New request field -> Swift request in `AutomationServer.swift`, TypeScript request in `client.node.ts`, and the tool, in one commit
- Adobe-only behavior -> `products/apps/adobe/atelier/server`

Builds and installs:
- `nx install Rasad` and `nx install Atelier` rebuild the app and re-register its server; Claude Code reconnects, keeping handles in `handles.sqlite`
