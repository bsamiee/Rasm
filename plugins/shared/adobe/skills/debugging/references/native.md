# [NATIVE]

Native plugins, CEP panels, and Photoshop Generator run outside UXP.

## [01]-[NATIVE_PLUGINS]

Attachability decides between a native debugger and `sample` with `.ips` reports:
1. `codesign -d --entitlements - "<app>" | rg get-task-allow` prints a match for an attachable host
2. `dwarfdump --uuid <plugin> <plugin>.dSYM` confirms binary and dSYM share one UUID

Host facts:
- Release and Beta builds differ in entitlements, so step 1 reads the exact bundle executing each plugin
- After Effects Beta and its render engine include `get-task-allow`
- After Effects Beta requires an empty `/Library/Application Support/Adobe/After Effects (Beta)/developer-mode` file
- Premiere Pro executes exports inside `Contents/MacOS/PProHeadless` (holds its own `get-task-allow`); attach to `PProHeadless` for exporter code
- InDesign debug symbols distribute separately per release build
- UXP hybrid `.uxpaddon` libraries follow the same native entitlement gate while their JavaScript side uses UXP debugging

## [02]-[CEP_PANELS]

CEP panels run in CEF with Chrome DevTools Protocol while panel ExtendScript runs in the host engine:
1. Run `defaults write com.adobe.CSXS.12 PlayerDebugMode 1` and add `.debug` mapping `<Host Name="<host code>" Port="<port>"/>` at extension root
2. Run `curl -s http://127.0.0.1:<port>/json/list` once panel opens (each port must be unique on host)
3. Connect a CDP client to the panel target's `webSocketDebuggerUrl`

## [03]-[GENERATOR]

Photoshop Generator plugins run in `<Photoshop app>/Contents/MacOS/node` with core script `<Photoshop app>/Contents/Required/Generator-builtin/app.js`:
1. Disable built-in Generator and enable remote connections in Photoshop's Plug-ins preferences, then restart Photoshop
2. Start Generator with `"<Photoshop app>/Contents/MacOS/node" --inspect=127.0.0.1:<port> <core>/app.js -P <password> -f <plugin folder>`
3. Start the plugin from Photoshop's File > Generate menu
4. Attach a Node inspector client to `127.0.0.1:<port>`

Generator facts:
- JSX a Generator plugin sends executes inside Photoshop, outside Node breakpoints
- Generator writes logs to `~/Library/Logs/Adobe/<Photoshop folder>/Generator/generator_latest.txt`
- Built-in and development Generator instances cannot operate on one document simultaneously
