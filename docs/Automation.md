# [AUTOMATION]

Rasad, Atelier, and risman let agents drive Mac applications in the background, without taking focus from the person.

## [01]-[PARTS]

Products sit on one set of libraries:

| [INDEX] | [PART]   | [WHAT_IT_IS]                                                            | [FOLDER]                                |
| :-----: | :------- | :---------------------------------------------------------------------- | :-------------------------------------- |
|  [01]   | Rasad    | MCP server driving every Mac application no other server claims         | `products/macos/rasad`                  |
|  [02]   | Atelier  | Same MCP server for Adobe applications, with Adobe tools added          | `products/apps/adobe/atelier`           |
|  [03]   | `risman` | Claude Code plug-in delivering server events to the agent between calls | `plugins/claude/risman`                 |
|  [04]   | Libs     | Every piece of logic the products share                                 | `libs/swift/macos`, `libs/typescript/…` |

Rasad and Atelier are one program built twice: each product supplies its entry point, name, claimed applications, and extras, and the libraries do the rest. A fix in a library reaches both products at their next install.

## [02]-[RUNTIME]

Each product runs as a Node process and a Swift process:

```mermaid
flowchart LR
    agent(["Claude Code agent"])
    risman["risman hooks"]
    node["Node server<br/>launchd agent, localhost port"]
    swift["Swift automation server<br/>the app's own executable"]
    apps(["Mac applications"])

    agent -->|MCP over HTTP| node
    risman -->|handles API over HTTP| node
    node -->|JSON lines on stdin and stdout| swift
    swift -->|Accessibility, Apple Events, window server, screen capture| apps
```

Startup:
1. Opening the app from an Applications folder registers its launch agent (`app.rasm.rasad.server` on port 7491, `app.rasm.atelier.server` on port 7490)
2. `launchd` holds the port and starts `Contents/Helpers/server`, the Node server built from the product's `server/main.ts`
3. Node server starts the app executable as a child process with piped stdin
4. Executable sees a pipe or socket on stdin and serves requests (`AutomationServer.main`) in place of registering the agent again

One tool call:
1. Agent calls a tool, for example `act`, over MCP
2. Tool code in `libs/typescript/ai/tools/applications` decides what to do
3. Tool sends a request to the Swift server through `libs/typescript/macos/automation/client.ts`
4. `libs/swift/macos/AutomationServer/AutomationRequest.swift` maps the request to the `Automation` module
5. `Automation` reads or drives the application and replies
6. Tool turns the reply into text and images for the agent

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
|  [08]   | `AutomationServer`         | Entry point (`EntryPoint.swift`) and request table (`AutomationRequest.swift`)              |
|  [09]   | `AppleEvents`              | Apple Events, scripting dictionaries, Automation consent                                    |
|  [10]   | `Applications`             | Installations, running instances, launches, pasteboard, and update checks                   |
|  [11]   | `CodeSigning`              | Static and running code signature inspection and requirement checks                         |
|  [12]   | `Keychain`                 | Keychain item queries and storage                                                           |
|  [13]   | `Launchd`                  | In-process XPC launchd domain management, service registration, and program identity        |
|  [14]   | `Privacy`                  | Privacy grants (Accessibility, Screen Recording, Post Event)                                |
|  [15]   | `SPI`                      | Private declarations, one submodule per exporting image, SkyLight and TCC linked            |

Key files:
- `Automation/Session/ApplicationSession.swift` watches one running instance: its windows, dialogs, controls, status, and exit, and sends each change as an event (`SessionQuit.swift` handles quit flows)
- `Automation/Session/SessionRegistry.swift` holds every session, watches crash and hang report folders for all of them, and builds the pushed state of all running applications
- `Automation/Actions/ActionStep.swift`, `ActionPlanner.swift`, and `ActionRunner.swift` decode, plan, execute, and verify action steps against a target instance
- `Automation/Interface/InterfaceTree.swift` reads Accessibility containers, controls, and options into the wire tree
- `Automation/Session/InstanceEvent.swift` lists every event a session can send
- `Automation/WindowServer/WindowConnection.swift` reports window creation, closing, moves, order, and hangs for every application on screen

## [04]-[TYPESCRIPT_LIBRARIES]

TypeScript holds the protocol and the tools:

| [INDEX] | [PACKAGE]                 | [FOLDER]                                | [HOLDS]                                                   |
| :-----: | :------------------------ | :-------------------------------------- | :-------------------------------------------------------- |
|  [01]   | `@rasm/macos-automation`  | `libs/typescript/macos/automation`      | Swift client, wire shapes, catalog, map, and descriptions |
|  [02]   | `@rasm/darwin`            | `libs/typescript/macos/darwin`          | Core Foundation, launchd, log, host, keychain, processes  |
|  [03]   | `@rasm/mcp`               | `libs/typescript/ai/protocol/mcp`       | MCP server: handles, notices, early answers, stored state |
|  [04]   | `@rasm/application-tools` | `libs/typescript/ai/tools/applications` | Six application tools (listed below)                      |

Key files in `libs/typescript/macos/automation`:
- `client.ts` lists every request the Swift server answers and keeps the pushed state
- `event.ts`, `element.ts`, `action.ts`, `capture.ts`, `failure.ts`, `application/installation.ts`, and `application/instance.ts` declare the shapes Swift sends
- `application/catalog.ts` lists the installed applications a server offers and resolves a name to one
- `interface/description.ts` declares the plug-in interface description contract, builds toolbar sources, merges sources, and composes them into the interface tree
- `interface/map.ts` remembers each application's menus and dialogs between runs

Key files in `libs/typescript/ai/protocol/mcp`:
- `server.ts` (`Server`) gives every tool call a handle, holds notices per handle, and returns calls early after `answer-within` (50s default)
- `store.ts` (`HandleStore`) saves handle state to `handles.sqlite`, so a server restart keeps it
- `handles.ts` (`HandlesApi`) declares the HTTP API risman calls
- `tool-call.ts` (`ToolCall`) registers toolkits with strict validation, nearest-parameter hints, progress reporting, and extra content blocks
- `peer-tools.ts` (`PeerTools`) defines the peer RPC group for forwarding tool calls to connected plug-ins
- `resource.ts` (`Resource`) registers schema-backed static and templated resources with change tracking
- `upstream.ts` (`Upstream`) forwards tools, resources, and prompts of other MCP servers and peer plug-ins, which Atelier uses for Adobe's own servers and its UXP plug-ins
- `cli.ts` (`Cli`) starts the server over Streamable HTTP or stdio and reads its settings
- `config.ts` (`McpConfig`) reads `.mcp.json` server entries and resolves configured server URLs

Key files in `libs/typescript/ai/tools/applications`:
- `lifecycle.ts`, `view.ts`, `inspect.ts`, `act.ts`, `execute-script.ts`, `diagnostics.ts` hold one tool each
- `target.ts` holds each handle's target and attached applications, and one watch per attached running instance
- `notices.ts` turns application events into notices for each handle
- `interface-index.ts` and `outline.ts` name controls (`@a12`) and print interfaces as text
- `toolkit.ts` bundles the six tools and the hooks a product fills (`script`, `render`, `logs`, `source`), and `view` offers an object only with `render`

## [05]-[PRODUCTS]

Products hold what one product knows:

| [INDEX] | [FILE]                                      | [HOLDS]                                                     |
| :-----: | :------------------------------------------ | :---------------------------------------------------------- |
|  [01]   | `products/macos/rasad/Rasad.swift`          | One line calling `AutomationServer.main()`                  |
|  [02]   | `products/macos/rasad/server/main.ts`       | Server name, instructions, and the six tools with no extras |
|  [03]   | `products/apps/adobe/atelier/Atelier.swift` | Entry point reading Adobe's cached scripting dictionaries   |
|  [04]   | `.../atelier/server/main.ts`                | Six tools with Adobe hooks, plugin links, typography tools  |
|  [05]   | `.../atelier/server/scripts.ts`             | Script runtimes per Adobe application                       |
|  [06]   | `.../atelier/server/native.ts`              | Adobe applications' own MCP servers                         |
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
- Handles hold the target, the attached applications, interface reads, waiting notices, and band rows
- Server restarts keep the target, the attached applications, waiting notices, and band rows, and drop interface reads
- Attached instances that exit while the server restarts report their exit once it is back
- Handles live while a poll or tool call holds them and expire one idle hour after the last (`retention` setting), so a crashed session's handle goes
- Calls answer early with `early: call <n> <tool> keeps running` past the `answer-within` setting, or once the application asks, hangs, or exits, and their result arrives later as a notice
- Results lead with the notices that arrived since the last call

## [07]-[TARGET_AND_ATTACHMENT]

Target and attachment decide what an agent hears:
- Target is the application `inspect`, `act`, and `execute_script` work on, and `view` too except for a document, which it captures in every application showing it
- `applications open` sets the target
- Attached applications are every application a call names (`open`, `list` of one application, `close`, `diagnostics`), except one another server claims
- Attachments last for the handle's life, by bundle, through target changes, quits, crashes, and relaunches by any route
- Target instances and instances a running call holds use active observation mode: their session registers the full set of Accessibility notifications
- `act` and `inspect` use active observation on any instance they reach
- Other attached instances use passive observation mode: their session registers only window, sheet, and drawer creation, so it stays cheap while idle
- Passive sessions read a window when the window server reports it, which is how they see a new dialog
- `Watches` in `target.ts` runs one watch per attached running instance, switches observation modes as handles change, and releases it when unattached
- Failed watches reach every handle attaching the instance as a notice

What each kind of application reports:

| [INDEX] | [APPLICATION]        | [NOTICES]                                                 |
| :-----: | :------------------- | :-------------------------------------------------------- |
|  [01]   | Target               | Everything: windows, dialogs, hides, announcements, exits |
|  [02]   | Attached, not target | Dialogs, consent prompts, hangs and their reports, exits  |
|  [03]   | Not attached         | Nothing                                                   |

Dialogs in an attached application other than the target name `applications open <application>` as their answer, as `act` reaches the target alone. Applications no call has ever named reach no agent, so an agent working in an application launched elsewhere (a script, a test, another MCP server) names it once through `applications`.

## [08]-[EVENTS]

Events travel four steps:
1. `ApplicationSession` turns Accessibility, window server, process, and report folder changes into an `InstanceEvent`
2. Swift pushes the event, and `client.ts` publishes it as `changes`
3. `notices.ts` decides for each handle whether the event becomes a notice, and whether it interrupts a running agent
4. `server.ts` stores the notice on the handle, for the next result and for risman

## [09]-[RISMAN]

risman is one hooks module, `plugins/claude/risman/hooks/register.ts`, running inside Claude Code:
- Serves every local MCP server built on `@rasm/mcp`, Rasad and Atelier alike, and names no application or product
- Finds those servers by their tools: any tool served over HTTP from a loopback address
- Binds a handle for each agent on its first call to such a server (`POST /handles`) and adds it to every later call
- Waits on `GET /handles/<handle>/notices` and hands each notice to its agent between tool calls
- Shows rows the person acts on (a password prompt, a consent wait) in a band, and pressing a row brings that application forward
- Approves calls to every loopback HTTP MCP server, while a deny rule of the session still wins
- Keeps each handle until its agent ends, then releases it

risman adds delivery and nothing else:
- Without risman, notices still lead the next result of the same handle
- Server and library defects are fixed in the server or library, never covered in risman
- Server and risman both import the handles API from `libs/typescript/ai/protocol/mcp/handles.ts`

## [10]-[CHANGES]

Each kind of change has one place:
- Behavior both products need -> `libs/`, never a product folder
- Reads, inputs, and captures -> `libs/swift/macos/Automation`
- Tool behavior or text -> `libs/typescript/ai/tools/applications`
- Which events become notices -> `notices.ts`, and when notices reach an agent -> `libs/typescript/ai/protocol/mcp/server.ts`
- New request field -> Swift request in `AutomationRequest.swift`, TypeScript request in `client.ts`, and the tool, in one commit
- Adobe-only behavior -> `products/apps/adobe/atelier/server`
- Delivery into Claude Code -> `plugins/claude/risman`

Builds and installs:
- `nx install Rasad` and `nx install Atelier` rebuild an app and restart its server, while connected agents keep their connection
