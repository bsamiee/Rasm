# [NATIVE]

Native plug-ins, CEP panels, and Photoshop Generator, each a runtime apart from UXP.

## [01]-[NATIVE_PLUG_INS]

Gate read before an attach:
1. `codesign -d --entitlements - "<app>" | rg get-task-allow` prints the entitlement, none -> no native attach, and a `sample` or crash report stands in
2. `dwarfdump --uuid <plug-in binary> <plug-in dSYM>` prints one UUID for both

Facts:
- Entitlements differ between a release and its Beta, so the gate reads the build that runs the plug-in
- After Effects Beta and its render engine carry `get-task-allow`
- After Effects Beta 2027 and later also need the empty file `/Library/Application Support/Adobe/After Effects (Beta)/developer-mode`, by Adobe's plug-in guide
- Premiere Pro exports in `Contents/MacOS/PProHeadless`, which carries its own `get-task-allow`, so exporter code attaches in that process
- InDesign debug symbols come apart from its SDK and match one release build alone
- UXP hybrid add-ons are native code under the same gate, and their JavaScript side takes a UXP session

Use `tool:debugging` for the native attach, symbols, and crash reports.

## [02]-[CEP_PANELS]

Panel code runs in CEF with Chrome's inspector, and its ExtendScript runs in the host's script engine:
1. `defaults write com.adobe.CSXS.12 PlayerDebugMode 1`, then a `.debug` file in the extension root maps `<Host Name="<host code>" Port="<port>"/>`
2. `curl -s http://127.0.0.1:<port>/json/list` lists the panel target after the host loads the panel, each port unique on the machine
3. Attach to its `webSocketDebuggerUrl` by `typescript:debugging`

## [03]-[GENERATOR]

Photoshop Generator plug-ins run in the Node at `Contents/MacOS/node` of Photoshop, with Generator's core at `Contents/Required/Generator-builtin/app.js`:
1. Turn built-in Generator off and remote connections on in Photoshop's Plug-ins preferences, then restart Photoshop
2. `"<Photoshop app>/Contents/MacOS/node" --inspect=127.0.0.1:<port> <core>/app.js -P <password> -f <plug-in folder>` starts Generator
3. Start the plug-in from Photoshop's File > Generate menu
4. Attach to the port by `typescript:debugging`

Facts:
- JSX that Generator sends runs in Photoshop, beyond a Node stop
- Logs sit in `~/Library/Logs/Adobe/<Photoshop folder>/Generator/generator_latest.txt`
- Built-in and development Generator never run on one document together
