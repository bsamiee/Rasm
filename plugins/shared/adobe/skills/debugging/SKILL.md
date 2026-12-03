---
name: debugging
description: "Use when code inside an Adobe application misbehaves at runtime and its cause is unproven (wrong value in a UXP plug-in or script, breakpoint that never binds, ExtendScript or Acrobat failure, host hang or crash), covering UXP broker sessions, reloads, ExtendScript stops, Acrobat failure lines, host logs, and crash reports"
---

# [ADOBE_DEBUGGING]

Covers UXP plug-ins and scripts, ExtendScript, and Acrobat JavaScript inside Photoshop, InDesign, Illustrator, After Effects, Premiere Pro, Media Encoder, and Acrobat on macOS. Use `tool:debugging` for the method, session answers, crash reports, and the report, `typescript:debugging` for js-debug and source maps, and `adobe:coding` for host APIs and manifests.

[REFERENCES]:
- [01]-[SCRIPTS](references/scripts.md): ExtendScript stops and syntax checks, and Acrobat JavaScript failures
- [02]-[NATIVE](references/native.md): Native plug-ins, CEP panels, and Photoshop Generator

## [01]-[ROUTES]

Each question takes one route:

| [INDEX] | [QUESTION]                                    | [ROUTE]                                 |
| :-----: | :-------------------------------------------- | :-------------------------------------- |
|  [01]   | Wrong value or exception in a UXP plug-in     | Broker session on the TypeScript line   |
|  [02]   | Wrong value in a UXP script                   | `Plugin/runScript` with `breakOnStart`  |
|  [03]   | Fixed source not running in the host          | Reload, then a stop on the fixed line   |
|  [04]   | Plug-in silent, no stop, no answer            | Host logs before any theory             |
|  [05]   | Host hangs, crashes, or quits                 | Sample or crash report, then host facts |
|  [06]   | ExtendScript stop or failure, Acrobat failure | `references/scripts.md`                 |
|  [07]   | Native plug-in, CEP panel, Generator plug-in  | `references/native.md`                  |

## [02]-[GATE]

Facts read before a UXP session, in order:
1. `cat "/Library/Application Support/Adobe/UXP/Developer/settings.json"` prints `{"developer": true}`, else every host refuses a development load
2. `applications` of server `atelier` lists the host running, else `applications` `open` with `activate` false
3. `lsof -nP -iTCP:14001 -sTCP:LISTEN` prints at most one listener, more than one -> quit all but one, as hosts dial the port announced to them
4. `jq '{id, host, entrypoints, main}' <build>/manifest.json` names the plug-in and its host
5. `jq '{version, sources}' <build>/main.js.map` prints sources relative to `<build>`, and `tail -c 150 <build>/main.js` names that map

Host gates beside the Illustrator rows of `adobe:coding`:
- Premiere Pro Beta needs `ThirdPartyUseStage` true in its Debug Database, else `require("premierepro")` throws in the plug-in console and in no log
- Media Encoder needs its own Developer Mode and a restart before a development load

## [03]-[BROKER]

Run `nx serve <project>` to start `@rasm/uxp/serve` for the built plug-in. Hosts take development loads from one broker on `127.0.0.1:14001` announced over Adobe's Vulcan bus as endpoint `UTDS` with payload `{"port":14001}`. The Nx broker announces itself through `VulcanAdapter` of `@adobe-fixed-uxp/uxp-devtools-helper` and calls `setServerDetails(true, '{"port":14001}')` once.

Requests on `ws://127.0.0.1:14001/socket/app` carry `command`, `action`, and `requestId`. Replies carry `{"command": "reply", "requestId": <n>}` with result fields or an `error`:
- Broker sends `{"command": "ready"}` when the host connects, and the host answers with `initRuntimeClient`
- `App/info` answers `appId` (the manifest `host.app` value), `appName`, `appVersion`, `uxpVersion`, and `supportedFeatures`
- `Plugin/load` with `"params": {"provider": {"type": "disk", "path": "<build>"}}` and `"breakOnStart": false` answers `pluginSessionId`
- `Plugin/reload` and `Plugin/unload` take `pluginSessionId`
- CDP travels as `{"command": "CDT", "pluginSessionId": "<session>", "cdtMessage": "<CDP JSON>"}` both ways
- Debuggers reach a session at `ws://127.0.0.1:14001/socket/cdt/<session>`, announced to the host by `Plugin/cdtConnected` and `Plugin/cdtDisconnected`

Broker rules:
- Start a broker after its host finished launching, as every recorded launch freeze followed a second dial of a broker announced twice
- One debugger holds a session, and a second one (an editor, Chrome DevTools, another agent) replaces the first
- Brokers send `Debugger.disable` for a debugger that left, as hosts keep its inspector session and a later pause holds the plug-in thread and every load

## [04]-[UXP_SESSION]

Sessions run in order:
1. After the plug-in loads, read its debugger URL from `nx serve` output or `webSocketDebuggerUrl` in the Nx broker's `/json/list`
2. `session` `attach` with language `javascript`, `websocket` set to the debugger URL, breakpoints in the `.ts` sources, and `settings` `{"cwd": "<build>"}`, where js-debug resolves relative map sources
3. Breakpoints read `bound` on their TypeScript line. Rebuild to reload a plug-in with `pending` breakpoints
4. Trigger the code by its real entry: a menu command, a panel action, a tool call reaching the plug-in, or a host event
5. `resume` `wait` answers a stop on the TypeScript line

Session facts:
- Hosts report no script parsed while no debugger was attached, so a plug-in loaded with none binds breakpoints after its next reload
- Stopped plug-ins hold their host's JavaScript thread, so a tool call that reached the breakpoint answers after `resume`
- `evaluate` runs at a stop alone, as UXP finds no execution context outside one
- Stops read named scalars and plain variables: InDesign crashes on a listing of `app` prototype getters, After Effects on an expanded `selectedProperties`
- Development loads replace an installed instance of one id, logging `Devtools: Removing existing plugin with id <id>`
- Direct loads take `breakOnStart` false, as js-debug's start-up probes crash a host held in its start-up frame
- Installed plug-ins take no debugger session and bind none of their map sources, so debugging runs a development load of the build
- InDesign closes debugger sessions before it calls panel unload handlers, so a breakpoint in `hide` or `destroy` never pauses

## [05]-[RELOAD]

Development loads run new code with no relaunch, and installed plug-ins at the next host launch alone. Reloads run in order:
1. Rebuild, then `rg -c '<changed text>' <build>/main.js` counts the changed source
2. Wait for `nx serve` to log a successful `Plugin/reload`. A reload can close the debugger session or return a new `pluginSessionId`
3. Rerun the failing operation, and a stop on its fixed line shows its new value

UXP scripts take a broker with script debugging where `App/info` lists `supportedFeatures.debugScripts` true. Elsewhere `execute_script` of server `atelier` answers their failure line:
- `Plugin/runScript` takes `"params": {"provider": {"type": "disk", "path": "<folder>"}, "fileName": "<script>", "userArgs": []}` and `"breakOnStart": true`
- Answers name a `pluginSessionId`, and `session` attaches to it with `stop_on_entry` true, so js-debug keeps the pause at line 1 (`Break on start`)
- `resume` runs the script, and debuggers joining before its runtime exists get no CDP answers and no stop

## [06]-[LOGS]

Host logs, read before any theory of a silent plug-in:
- `fd -I -t f UXPLogs ~/Library/Logs/Adobe --changed-within 1h` lists the UXP logs a recent run wrote, as folder names depart from app names
- Illustrator writes its UXP logs and `AIGeneral.log` under `Adobe Illustrator/<major.minor>/Adobe Illustrator/`
- `rg -n 'Error|<plugin id>' <log>` reads lines of form `[<time>][<thread>][<level>] [<scope>] <text>`
- `Trying to connect to uxp devtools cli service running at port 14001` marks each dial of a broker by the host
- `diagnostics` of server `atelier` `{"application": "<name>", "since": <seconds>, "find": "<text>"}` reads UXP logs, reports, samples, and unified log

## [07]-[HOST_FAILURES]

Host facts beside the crash method of `tool:debugging`:
- Launch freeze with a broker listening -> quit the broker, let its host finish launching, then start it again
- `sample <pid> 1 -file <scratch>/<host>.txt` reads an Adobe host with no entitlement
- InDesign unload hang -> the sample shows its main thread in `PluginRuntime::destroy`, a DOM call in a release path `adobe:coding` names
- Adobe Crash Processor deletes a new `.ips` soon after a crash, so `cp` it from `~/Library/Logs/DiagnosticReports/` to `<scratch>` before a relaunch
- Adobe frames carry a module and an offset and no symbol, so a cause in Adobe code stays unproven from frames alone
- InDesign quit crash `EXC_BAD_ACCESS` in `__dynamic_cast` under `VulcanMessage5.dylib` says nothing of the plug-in
- After Effects opens `Crash Repair Options` at the launch after a crash, answered by `act` of server `atelier` with key `return` (Continue)
- `-1712` from a tool call -> a modal dialog or a stopped debugger holds the host: `view` of server `atelier` shows a modal, `session` `list` a stop

## [08]-[BRANCHES]

- Breakpoint `pending` after a reload -> map sources fail from `cwd`: fix `<build>` or its map, never debug a copy elsewhere
- Breakpoint `bound` and no stop after the trigger -> code not reached: read host logs, then move the breakpoint up its call path
- Session `detached` or changed `pluginSessionId` after reload -> attach to current `webSocketDebuggerUrl` from the Nx broker's `/json/list`
- Host crash during a stop -> keep its report, relaunch, and stop again reading named scalars alone
- `require("<host>")` throwing in the plug-in console -> a host gate missing
- `Plugin/load` answered with an `error` -> host refused the manifest, named in its UXP log
- `Plugin/load` unanswered within seconds -> a modal dialog, an earlier instance of the id held paused, or Illustrator's entry point refusal
- Illustrator's entry point refusal logs `no supported entry points in plugin` to `AIGeneral.log` and never answers the load

## [09]-[PROOF]

1. Rerun the failing operation in its running host, where a stop on its fixed line shows a corrected value or its tool call returns an expected one
2. Install `<build>`, relaunch its host, rerun the operation, and read no `Error` line of the plug-in in its UXP log

Report fields beside the block of `tool:debugging`:
- Host: application, build, and UXP version from `App/info` or the UXP log
- Build: manifest id and map file of the session
