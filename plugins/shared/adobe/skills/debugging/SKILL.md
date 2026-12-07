---
name: debugging
description: "Use when code inside an Adobe application misbehaves at runtime and its cause is unproven (wrong value in a UXP plugin or script, breakpoint that never binds, ExtendScript or Acrobat failure, host hang or crash), covering UXP Developer Tools sessions, reloads, ExtendScript stops, Acrobat failure lines, host logs, and crash reports"
---

# [ADOBE_DEBUGGING]

Runtime diagnosis for UXP plugins and scripts, ExtendScript, and Acrobat JavaScript inside Adobe applications on macOS.

[REFERENCES]:
- [01]-[SCRIPTS](references/scripts.md): ExtendScript syntax checks, DAP debugging, and Acrobat JavaScript failures
- [02]-[NATIVE](references/native.md): Native plugins, CEP panels, and Photoshop Generator

## [01]-[GATE]

Verify host readiness before starting a UXP session:
1. `cat "/Library/Application Support/Adobe/UXP/Developer/settings.json"` prints `{"developer": true}`, else every host rejects development loads
2. `pgrep -fl "<host>"` confirms host execution; otherwise start it in background with `open -g -a "<host>"`
3. `lsof +c 0 -nP -iTCP:<port> -sTCP:LISTEN` lists `Adobe\x20UXP\x20Developer\x20Tools` on `port` from `app_prefs.json` (default `14001`)
4. `jq '{id, host, entrypoints, main}' <build>/manifest.json` confirms plugin id, host target, and entrypoints
5. Read each built script's `sourceMappingURL`; for external maps, `jq '{sourceRoot, sources}' <map>` confirms `sourceRoot` and `sources`

Host-specific development gates:
- `app_prefs.json` sits under `~/Library/Application Support/Adobe/Adobe UXP Developer Tool/`
- Premiere Pro Beta requires `ThirdPartyUseStage` enabled in its Debug Database, else `require("premierepro")` throws in console with no log entry
- Media Encoder accepts development loads in Beta alone; release builds close the developer socket with code 1008
- Illustrator requires `EnableThirdPartyUXP` in `AIFeatures.cfg` and at least one `panel` or `command` entrypoint in `manifest.json`

## [02]-[SERVICE]

UXP Developer Tools (UDT) serves `127.0.0.1:<port>` over Vulcan endpoint `UTDS`, and hosts dial it. Clients exchange JSON over `ws://127.0.0.1:<port>/socket/cli`:
- `didAddRuntimeClient {id, app}` announces each connected host (`appId`, `appName`, `appVersion`, `uxpVersion`, `supportedFeatures`)
- Initial host enumeration ends at `didCompleteConnection`
- Commands send `{"command": "proxy", "clientId": <id>, "requestId": <n>, "message": {"command": "Plugin", "action": "<action>"}}`
- Replies hold `{"command": "reply", "requestId": <n>}` with result fields or `error`
- `load` sends `"params": {"provider": {"type": "disk", "path": "<build>"}}` and `"breakOnStart": false`, returning `pluginSessionId`
- Setting `breakOnStart: true` on `load` hangs Media Encoder during startup
- `debug`, `reload`, and `unload` take `pluginSessionId`; `debug` returns `wsdebugUrl` (`ws=127.0.0.1:<port>/socket/cdt/<session>`)
- Service streams `hostAppLog` per UXP log entry, `didPluginUnloaded {plugin}` on unload, and `didRemoveRuntimeClient` on host exit

Service rules:
- Open the host before starting UDT (`open -g -a "Adobe UXP Developer Tools"`); UDT rewrites `app_prefs.json` on quit, losing live port edits
- One CDP client owns each session; await `Debugger.disable` before closing the WebSocket to avoid orphaned paused sessions
- `reload` preserves the active debug session and breakpoints, allowing load-time code to stop on reload
- `unload` accepts only sessions loaded by the running UDT; a fresh `load` of that id replaces existing instances
- `Target.setDiscoverTargets` on `/socket/browser_cdt/?adobe-uxp-app-id=<appId>` lists development loads as `page` targets (installed plugins omitted)
- UDT run with `--cdtDebugWsUrl=<wsdebugUrl>` (raw `ws=...` string) and `--details='{"plugin":{"name":"<id>"},"app":{"name":"<host>"}}'` opens UI

## [03]-[UXP_SESSION]

Run a UXP debugging session in sequence:
1. Send `load` for `<build>` over `/socket/cli`, then send `debug` with `pluginSessionId` to obtain `wsdebugUrl`
2. Strip the leading `ws=` from `wsdebugUrl`, connect CDP to `ws://<rest>`, enable `Debugger`, set breakpoints, send `Runtime.runIfWaitingForDebugger`
3. Trigger the target path through its real entry (menu command, panel control, or host event)
4. Inspect frames and variables when `Debugger.paused` fires

Session rules:
- Hosts emit no `Debugger.scriptParsed` events before attach; reload a loaded plugin to bind breakpoints on load-time code
- Paused plugins block the host JavaScript thread until resumed; `Runtime.evaluate` executes only while paused
- Inspect named scalars and plain locals: expanding `app` prototype getters crashes InDesign and expanding `selectedProperties` crashes After Effects
- Development loads replace running or installed instances of that id (`Devtools: Removing existing plugin with id <id>`)
- Installed plugins accept no debugger attach; InDesign closes sessions before unload handlers, preventing pauses in `hide` or `destroy`

## [04]-[RELOAD_AND_SCRIPTS]

Development builds reload without restarting the host (installed plugins require host restart):
1. Rebuild `<build>` and verify output contains the edit with `rg -Fq -- '<changed text>' <built script>`
2. Send `reload` with the existing `pluginSessionId` (breakpoints persist across reload)
3. Rerun failing operations and confirm updated values at each stop

UXP scripts (`.idjs`, `.psjs`) support debugging where `supportedFeatures.debugScripts` is true:
- Send `runScript` with `"params": {"provider": {"type": "disk", "path": "<folder>"}, "fileName": "<script>", "userArgs": []}`
- Pass `pluginSessionId` from `runScript` to `debug`, then attach CDP to `wsdebugUrl` with `ws=` stripped
- Hosts hold script execution until CDP sends `Debugger.enable` and `Runtime.runIfWaitingForDebugger`, pausing at `Break on start`
- Wait for `Break on start` before calling `Runtime.evaluate`, else evaluation steals the entry pause

## [05]-[LOGS]

Read host logs before hypothesizing on silent plugins:
- `fd -I -t f UXPLogs ~/Library/Logs/Adobe --changed-within 1h` locates recent UXP log files
- Illustrator writes UXP logs and `AIGeneral.log` under `~/Library/Logs/Adobe/Adobe Illustrator/<major.minor>/Adobe Illustrator/`
- `rg -n 'Error|<plugin id>' <log>` reads `[<time>][<thread>][<level>] [<scope>] <text>` entries
- `Trying to connect to uxp devtools cli service running at port <port>` in UXP logs confirms host dial attempts
- `hostAppLog` frames on `/socket/cli` stream UXP logs live; UDT writes startup and port errors to `Logs/appLogs-<date>.log` beside `app_prefs.json`
- Query macOS unified logs with `log show --last 10m --predicate 'process CONTAINS "<host>"'`

## [06]-[HOST_FAILURES]

- Startup freeze with UDT listening -> quit UDT, wait for host startup to complete, then start UDT again
- `sample <pid> 1 -file <out>/<host>.txt` captures hang stacks on Adobe hosts without `get-task-allow`
- InDesign unload hang -> `sample` shows main thread in `PluginRuntime::destroy`, caused by a DOM call during unload or scope release
- Adobe Crash Processor deletes new `.ips` reports rapidly; copy from `~/Library/Logs/DiagnosticReports/` immediately before restarting
- Adobe binary frames hold module and offset without symbols; InDesign quit `EXC_BAD_ACCESS` in `VulcanMessage5.dylib` is unrelated to plugins
- After Effects displays `Crash Repair Options` on the next start after a crash (dismiss with Return for Continue)
- Apple event `-1712` timeout -> modal dialog or paused debugger blocks the host; check open dialogs and active CDP pauses

## [07]-[BRANCHES]

- Breakpoint stays `pending` after load -> source map paths fail from `<build>`; fix build source maps
- Breakpoint `bound` without pausing -> path unreached; inspect UXP logs and place an earlier breakpoint on the call path
- Session disconnects after external reload -> send `debug` on the new session and reattach CDP
- Host crashes during inspection -> copy `.ips` report, restart host, and inspect named scalars alone
- `require("<host>")` throws in console -> host development gate disabled
- Host missing from `didAddRuntimeClient` -> host closed, gate disabled, or UXP log dialing another port
- Port conflict on UDT start -> `appLogs-<date>.log` prints `Port <port> is already in use`; free the port and restart UDT
- `load` returns `error` -> host rejected `manifest.json` (reason recorded in UXP log)
- `load` hangs without reply -> modal dialog open, paused prior session, or Illustrator refusal (`no supported entry points` in `AIGeneral.log`)
- `runScript` times out (`Plugin run script timed out`) -> cancel active host script dialog and retry
