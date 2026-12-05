---
name: debugging
description: "Use when code inside an Adobe application misbehaves at runtime and its cause is unproven (wrong value in a UXP plug-in or script, breakpoint that never binds, ExtendScript or Acrobat failure, host hang or crash), covering UXP Developer Tools sessions, reloads, ExtendScript stops, Acrobat failure lines, host logs, and crash reports"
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
|  [01]   | Wrong value or exception in a UXP plug-in     | Plug-in session on the TypeScript line  |
|  [02]   | Wrong value in a UXP script                   | Script session on its source line       |
|  [03]   | Fixed source not running in the host          | Reload, then a stop on the fixed line   |
|  [04]   | Plug-in silent, no stop, no answer            | Host logs before any theory             |
|  [05]   | Host hangs, crashes, or quits                 | Sample or crash report, then host facts |
|  [06]   | ExtendScript stop or failure, Acrobat failure | `references/scripts.md`                 |
|  [07]   | Native plug-in, CEP panel, Generator plug-in  | `references/native.md`                  |

## [02]-[GATE]

Facts read before a UXP session, in order:
1. `cat "/Library/Application Support/Adobe/UXP/Developer/settings.json"` prints `{"developer": true}`, else every host refuses a development load
2. `applications` of server `atelier` lists the host running, else `applications` `open` with `activate` false
3. `lsof +c 0 -nP -iTCP:<port> -sTCP:LISTEN` lists one listener, `Adobe\x20UXP\x20Developer\x20Tools`, where `<port>` is `port` of `~/Library/Application Support/Adobe/Adobe UXP Developer Tool/app_prefs.json`, else 14001
4. `jq '{id, host, entrypoints, main}' <build>/manifest.json` names the plug-in and its host
5. Read each built script's `sourceMappingURL`. For an external map, `jq '{sourceRoot, sources}' <map>` shows the source paths and root

Host gates beside the Illustrator rows of `adobe:coding`:
- Premiere Pro Beta needs `ThirdPartyUseStage` true in its Debug Database, else `require("premierepro")` throws in the plug-in console and in no log
- Media Encoder takes development loads in its Beta alone, as the service closes a release Media Encoder connection with code 1008

## [03]-[SERVICE]

UXP Developer Tools (UDT) runs the UXP developer service on `127.0.0.1:<port>`, announced over Adobe's Vulcan bus as endpoint `UTDS`, and hosts dial it. Tool clients speak JSON over `ws://127.0.0.1:<port>/socket/cli`:
- `didAddRuntimeClient {id, app}` names each host. The initial list ends at `didCompleteConnection`
- `app` holds `appId` (manifest `host.app`), `appName`, `appVersion`, `uxpVersion`, and `supportedFeatures`
- Clients send `{"command": "proxy", "clientId": <id>, "requestId": <n>, "message": {"command": "Plugin", "action": "<action>"}}` with the action's fields in `message`
- Replies carry `{"command": "reply", "requestId": <n>}` with result fields or an `error`
- `load` with `"params": {"provider": {"type": "disk", "path": "<build>"}}` and `"breakOnStart": false` answers `pluginSessionId`, as a load held at start-up hangs Media Encoder
- `debug`, `reload`, and `unload` take `pluginSessionId`, and `debug` answers `wsdebugUrl` as `ws=127.0.0.1:<port>/socket/cdt/<session>`
- Service sends `hostAppLog {details: {level, message, appInfo}}` per UXP log line of each host, `didPluginUnloaded {plugin}` when a host drops a plug-in, and `didRemoveRuntimeClient` when a host leaves

Service rules:
- Start the host before UDT. On macOS, Derang starts UDT in the background when a UXP attach finds no service
- UDT reads `app_prefs.json` at launch and writes it at quit, so a `port` edit made while UDT runs is lost
- One debugger holds a session, and a second one (an editor, Chrome DevTools, another agent) replaces the first
- Hosts keep a departed debugger's inspector session, where a later pause holds the plug-in thread and every load
- Debuggers wait for `Debugger.disable` before closing the session socket, including after a failed start
- `reload` keeps the session of `debug` with its enabled debugger and breakpoints, so load-time code stops in the reloaded run
- Development loads stay after their client leaves, and `unload` refuses a session the running UDT did not load, so a load of that id clears one
- `Target.setDiscoverTargets` on `/socket/browser_cdt/?adobe-uxp-app-id=<appId>` announces each development load as a `page` target, installed plug-ins none
- UDT's executable run with `--cdtDebugWsUrl=<wsdebugUrl> --details='{"plugin":{"name":"<id>"},"app":{"name":"<host>","version":"<version>"}}'` opens Adobe's UXP DevTools on one session for a person

## [04]-[UXP_SESSION]

Sessions run in order:
1. `session` `attach` with `uxp` `<build>` and breakpoints in the `.ts` sources loads the plug-in, and the session's end unloads it
2. Breakpoints read `bound` on their TypeScript line, and a load failure prints as `[stderr] Uncaught Error` output
3. Trigger the code by its real entry: a menu command, a panel action, a tool call reaching the plug-in, or a host event
4. `resume` `wait` answers a stop on the TypeScript line

Session facts:
- Sessions hold load-time code until its breakpoints are set, and reload a plug-in that ran it sooner, so that code can run twice
- Hosts report no script parsed while no debugger was attached, so a plug-in another client loaded binds breakpoints after its next reload
- Stopped plug-ins hold their host's JavaScript thread, so a tool call that reached the breakpoint answers after `resume`
- `evaluate` runs at a stop alone, as UXP finds no execution context outside one
- Stops read named scalars and plain variables: InDesign crashes on a listing of `app` prototype getters, After Effects on an expanded `selectedProperties`
- Development loads replace every instance of one id, installed or loaded earlier, logging `Devtools: Removing existing plugin with id <id>`
- Installed plug-ins take no debugger session and bind none of their map sources, so debugging runs a development load of the build
- InDesign closes debugger sessions before it calls panel unload handlers, so a breakpoint in `hide` or `destroy` never pauses

## [05]-[RELOAD]

Development loads run new code with no relaunch, and installed plug-ins at the next host launch alone. Reloads run in order:
1. Rebuild, then `rg -Fq -- '<changed text>' <built script>` exits 0 if the script contains that text
2. `session` `restart` loads the new build under the same session id, its breakpoints kept
3. Rerun the failing operation, and a stop on its fixed line shows its new value

UXP scripts take a debugger where `supportedFeatures.debugScripts` is true, and elsewhere `execute_script` of server `atelier` answers their failure line:
- `session` `attach` with `uxp` `<folder>/<script>.idjs` or `.psjs` runs the script to its breakpoints, and its end reads `state: detached`
- Other clients send `runScript` with `"params": {"provider": {"type": "disk", "path": "<folder>"}, "fileName": "<script>", "userArgs": []}`, its `pluginSessionId` taken by `debug`
- Hosts hold the script until a debugger sends `Debugger.enable`, then `Runtime.runIfWaitingForDebugger`, and pause it with reason `Break on start`
- `Runtime.evaluate` waits for that pause, as one sent sooner takes the pause inside its own code

## [06]-[LOGS]

Host logs, read before any theory of a silent plug-in:
- `fd -I -t f UXPLogs ~/Library/Logs/Adobe --changed-within 1h` lists the UXP logs a recent run wrote, as folder names depart from app names
- Illustrator writes its UXP logs and `AIGeneral.log` under `Adobe Illustrator/<major.minor>/Adobe Illustrator/`
- `rg -n 'Error|<plugin id>' <log>` reads lines of form `[<time>][<thread>][<level>] [<scope>] <text>`
- `Trying to connect to uxp devtools cli service running at port <port>` marks each dial of the service by the host
- `hostAppLog` frames on `/socket/cli` carry each host's UXP log lines as the host writes them
- UDT writes its service start and failures to `Logs/appLogs-<date>.log` beside `app_prefs.json`
- `diagnostics` of server `atelier` `{"application": "<name>", "since": <seconds>, "find": "<text>"}` reads UXP logs, reports, samples, and unified log

## [07]-[HOST_FAILURES]

Host facts beside the crash method of `tool:debugging`:
- Launch freeze with UDT listening -> quit UDT, let its host finish launching, then open UDT again
- `sample <pid> 1 -file <scratch>/<host>.txt` reads an Adobe host with no entitlement
- InDesign unload hang -> the sample shows its main thread in `PluginRuntime::destroy`, a DOM call in a release path `adobe:coding` names
- Adobe Crash Processor deletes a new `.ips` soon after a crash, so `cp` it from `~/Library/Logs/DiagnosticReports/` to `<scratch>` before a relaunch
- Adobe frames carry a module and an offset and no symbol, so a cause in Adobe code stays unproven from frames alone
- InDesign quit crash `EXC_BAD_ACCESS` in `__dynamic_cast` under `VulcanMessage5.dylib` says nothing of the plug-in
- After Effects opens `Crash Repair Options` at the launch after a crash, answered by `act` of server `atelier` with key `return` (Continue)
- `-1712` from a tool call -> a modal dialog or a stopped debugger holds the host: `view` of server `atelier` shows a modal, `session` `list` a stop

## [08]-[BRANCHES]

- Breakpoint `pending` after a load -> map sources fail from `<build>`: fix its map, never debug a copy elsewhere
- Breakpoint `bound` and no stop after the trigger -> code not reached: read host logs, then move the breakpoint up its call path
- Session `detached` after a reload by another client -> `session` `restart`
- Host crash during a stop -> keep its report, relaunch, and stop again reading named scalars alone
- `require("<host>")` throwing in the plug-in console -> a host gate missing
- No `didAddRuntimeClient` for the manifest's `host.app` -> host closed, its gate off, or its UXP log dialing another port
- Another process on `<port>` at UDT's launch -> `appLogs-<date>.log` holds `Port <port> is already in use`, and UDT serves nothing until it quits and relaunches with the port free
- `load` answered with an `error` -> host refused the manifest, named in its UXP log
- `load` unanswered within seconds -> a modal dialog, an earlier instance of the id held paused, or Illustrator's entry point refusal
- `runScript` refused with `Plugin run script timed out` -> busy host: `act` of server `atelier` cancels the script dialog, then attach again
- Illustrator's entry point refusal logs `no supported entry points in plugin` to `AIGeneral.log` and never answers the load

## [09]-[PROOF]

1. Rerun the failing operation in its running host, where a stop on its fixed line shows a corrected value or its tool call returns an expected one
2. Install `<build>`, relaunch its host, rerun the operation, and read no `Error` line of the plug-in in its UXP log

Report fields beside the block of `tool:debugging`:
- Host: application, build, and UXP version from `didAddRuntimeClient` or the UXP log
- Build: manifest id and map file of the session
