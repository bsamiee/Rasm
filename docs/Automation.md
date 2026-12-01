# [AUTOMATION]

Rasad, Atelier, and risman let agents drive Mac applications in the background, without taking focus from the person.

## [01]-[PARTS]

Products sit on one set of libraries:

| [INDEX] | [PART]   | [WHAT_IT_IS]                                                            | [FOLDER]                                |
| :-----: | :------- | :---------------------------------------------------------------------- | :-------------------------------------- |
|  [01]   | Rasad    | MCP server driving every Mac application no other server claims         | `products/macos/rasad`                  |
|  [02]   | Atelier  | Same MCP server for Adobe applications, with Adobe tools added          | `products/apps/creative-cloud/atelier`  |
|  [03]   | `risman` | Claude Code plug-in delivering server events to the agent between calls | `plugins/claude/risman`                 |
|  [04]   | Libs     | Every piece of logic the products share                                 | `libs/swift/macos`, `libs/typescript/…` |

Rasad and Atelier are one program built twice: each product supplies a name, the applications it claims, and its extras, and the libraries do the rest. A fix in a library reaches both products at their next install.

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
1. Opening the app (`Rasad.app`, `Atelier.app`) registers its launch agent (`app.rasm.rasad.server` on port 7491, `app.rasm.atelier.server` on port 7490)
2. `launchd` holds the port and starts `Contents/Helpers/server`, the Node server built from the product's `server/main.ts`
3. Node server starts the app executable as a child process with piped stdin
4. Executable sees piped stdin and serves requests (`AutomationServer.main`) in place of registering the agent again

One tool call:
1. Agent calls a tool, for example `act`, over MCP
2. Tool code in `libs/typescript/ai/tools/applications` decides what to do
3. Tool sends a request to the Swift server through `libs/typescript/macos/automation/client.ts`
4. `libs/swift/macos/AutomationServer/AutomationRequest.swift` maps the request to the `Automation` module
5. `Automation` reads or drives the application and replies
6. Tool turns the reply into text and images for the agent

Swift also pushes a stream the Node server keeps current: installed applications, running instances, application events, interface observations, login session, and system pressure.

## [03]-[SWIFT_LIBRARIES]

`libs/swift/macos` holds every macOS call:

| [INDEX] | [FOLDER]                   | [HOLDS]                                                                        |
| :-----: | :------------------------- | :----------------------------------------------------------------------------- |
|  [01]   | `Automation/Accessibility` | Accessibility reads, act steps, one observer per watched application           |
|  [02]   | `Automation/Input`         | Keyboard and pointer events posted to a background application                 |
|  [03]   | `Automation/Interface`     | Interface model, locators, pointer placement, observations                     |
|  [04]   | `Automation/ScreenCapture` | Screenshots, recordings, text recognition                                      |
|  [05]   | `Automation/WindowServer`  | Window server notices for every window, front-list holds                       |
|  [06]   | `Automation/Workspace`     | Installations, running instances, launches, events, pasteboard, search         |
|  [07]   | `AutomationServer`         | Entry point (`EntryPoint.swift`) and request table (`AutomationRequest.swift`) |
|  [08]   | `AppleEvents`              | Apple Events and scripting dictionaries                                        |
|  [09]   | `Launchd`                  | Launch agent registration                                                      |
|  [10]   | `Privacy`                  | Privacy grants (Accessibility, Screen Recording, Automation)                   |
|  [11]   | `SPI`                      | Private macOS symbols, declared once in `SPI.h`                                |

Key files:
- `Automation/Accessibility/InstanceObserver.swift` watches one running application: its windows, dialogs, controls, status, and exit, and sends each change as an event
- `Automation/Accessibility/InstanceObservers.swift` holds every observer and builds the pushed state of all running applications
- `Automation/Workspace/InstanceEvent.swift` lists every event an observer can send
- `Automation/WindowServer/WindowServer.swift` reports window creation, closing, and hangs for every application on screen

## [04]-[TYPESCRIPT_LIBRARIES]

TypeScript holds the protocol and the tools:

| [INDEX] | [FOLDER]                                | [HOLDS]                                                                     |
| :-----: | :-------------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | `libs/typescript/macos/automation`      | Swift server client, wire models, interface map store                       |
|  [02]   | `libs/typescript/macos/launchd`         | Launch agent facts the Node server reads (port, sockets)                    |
|  [03]   | `libs/typescript/macos/darwin`          | Darwin system calls through `node:ffi`                                      |
|  [04]   | `libs/typescript/ai/protocol/mcp`       | General MCP server: handles, notices, early answers, stored state, settings |
|  [05]   | `libs/typescript/ai/tools/applications` | Six tools and the state a handle holds                                      |

Key files in `libs/typescript/macos/automation`:
- `client.ts` lists every request the Swift server answers and keeps the pushed state
- `event.ts`, `element.ts`, `act.ts`, `capture.ts`, `application/*` declare each wire shape, matching the Swift types field by field
- `interface/map.ts` remembers each application's menus and dialogs between runs

Key files in `libs/typescript/ai/protocol/mcp`:
- `server.ts` gives every tool call a handle, holds notices per handle, and returns a call early after 50 seconds
- `store.ts` saves handles to `handles.sqlite`, so they survive a server restart
- `handles.ts` declares the HTTP API risman calls
- `cli.ts` starts the server and reads its settings
- `upstream.ts` forwards tools of other MCP servers, which Atelier uses for Adobe's own servers

Key files in `libs/typescript/ai/tools/applications`:
- `applications.ts`, `view.ts`, `inspect.ts`, `act.ts`, `execute-script.ts`, `diagnostics.ts` hold one tool each
- `target.ts` holds the target, the attached applications, and the watch of each running instance
- `notices.ts` turns application events into notices for each handle
- `address.ts` and `outline.ts` name controls (`@a12`) and print interfaces as text
- `toolkit.ts` bundles the six tools and the hooks a product fills (`script`, `render`, `logs`, `source`, `toolbar`)

## [05]-[PRODUCTS]

Products hold only what one product knows:

| [INDEX] | [FILE]                                               | [HOLDS]                                                     |
| :-----: | :--------------------------------------------------- | :---------------------------------------------------------- |
|  [01]   | `products/macos/rasad/Rasad.swift`                   | One line calling `AutomationServer.main()`                  |
|  [02]   | `products/macos/rasad/server/main.ts`                | Server name, instructions, and the six tools with no extras |
|  [03]   | `products/apps/creative-cloud/atelier/Atelier.swift` | Entry point reading Adobe's cached scripting dictionaries   |
|  [04]   | `.../atelier/server/main.ts`                         | Six tools with Adobe hooks, plugin links, typography tools  |
|  [05]   | `.../atelier/server/scripts.ts`                      | Script runtimes per Adobe application                       |
|  [06]   | `.../atelier/server/native.ts`                       | Adobe applications' own MCP servers                         |
|  [07]   | `.../atelier/server/declarations.ts`                 | Type declarations scripts are checked against               |
|  [08]   | `.../atelier/server/applications.ts`                 | Adobe listing, logs, and toolbars                           |

Claims decide which server drives an application:
- Atelier's `Info.plist` states `AutomationServerClaim` with prefix `com.adobe.`
- Atelier drives only claimed applications
- Rasad lists claimed applications as `driven by atelier` and refuses to open them

## [06]-[HANDLES]

Handles keep each agent's state apart:
- First call without a `handle` gets a new one, and later calls pass it back
- Handles store the target, the attached applications, interface reads, and waiting notices
- Idle handles expire after one hour (`retention` setting)
- Calls running past 50 seconds answer `early: call N keeps running`, and their result arrives later as a notice
- Results lead with the notices that arrived since the last call

## [07]-[TARGET_AND_ATTACHMENT]

Target and attachment decide what an agent hears:
- Target is the one application `view`, `inspect`, `act`, and `execute_script` work on, and `applications open` sets it
- Attached applications are every application a call names (`open`, `list` of one application, `close`, `diagnostics`)
- Attachments last for the handle's life, by bundle, through target changes, quits, crashes, and relaunches by any route
- Target instances are driven: their observer receives every Accessibility notification
- Other attached instances are attended: their observer receives only window, sheet, and drawer creation, so it costs nothing while idle
- `Watches` in `target.ts` keeps every running instance of an attached application watched at its depth, and stops watching the rest

What each kind of application reports:

| [INDEX] | [APPLICATION]        | [NOTICES]                                                 |
| :-----: | :------------------- | :-------------------------------------------------------- |
|  [01]   | Target               | Everything: windows, dialogs, hides, announcements, exits |
|  [02]   | Attached, not target | Dialogs, consent prompts, hangs, crash reports, exits     |
|  [03]   | Not attached         | Nothing                                                   |

Dialogs in an attached application other than the target name `applications open <application>` as their answer, as `act` reaches the target alone. Applications no call has ever named reach no agent, so an agent working in an application launched elsewhere (a script, a test, another MCP server) names it once through `applications`.

## [08]-[EVENTS]

Events travel four steps:
1. `InstanceObserver` turns Accessibility and window server callbacks into an `InstanceEvent`
2. Swift pushes the event, and `client.ts` publishes it as `changes`
3. `notices.ts` decides for each handle whether the event becomes a notice
4. `server.ts` stores the notice on the handle, for the next result and for risman

## [09]-[RISMAN]

risman is one hooks module, `plugins/claude/risman/hooks/register.ts`, running inside Claude Code:
- Serves every local MCP server built on `@rasm/mcp`, Rasad and Atelier alike, and names no application or product
- Finds those servers by their tools: any tool served over HTTP from `localhost`
- Binds a handle for each agent on its first call to such a server (`POST /handles`) and adds it to every later call
- Waits on `GET /handles/<handle>/notices` and hands each notice to its agent between tool calls
- Shows rows the person acts on (a password prompt, a consent wait) in a band, and pressing a row brings that application forward
- Approves calls to these servers, while a deny rule of the session still wins
- Releases an agent's handles when the agent ends

risman adds delivery and nothing else:
- Without risman, notices still lead the next result of the same handle
- Server and library defects are fixed in the server or library, never covered in risman
- Handles API shapes live once in `libs/typescript/ai/protocol/mcp/handles.ts`, which both risman and the server import

## [10]-[CHANGES]

Each kind of change has one place:
- Behavior both products need -> `libs/`, never a product folder
- Reads, inputs, and captures -> `libs/swift/macos/Automation`
- Tool behavior or text -> `libs/typescript/ai/tools/applications`
- Handles, notices, early answers -> `libs/typescript/ai/protocol/mcp`
- New request field -> Swift request in `AutomationRequest.swift`, TypeScript request in `client.ts`, and the tool, in one commit
- Adobe-only behavior -> `products/apps/creative-cloud/atelier/server`
- Notice timing or routing to agents -> `plugins/claude/risman`

Builds and installs:
- `nx build Rasm-Package` builds the Swift libraries
- `nx run-many -t check -p @rasm/macos-automation @rasm/application-tools @rasm/rasad @rasm/atelier` checks the TypeScript side
- `nx install Rasad` and `nx install Atelier` rebuild an app and restart its server, while connected agents keep their connection
