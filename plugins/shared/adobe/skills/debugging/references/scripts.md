# [SCRIPTS]

ExtendScript and Acrobat JavaScript run inside host engines outside UXP, answering failures with body line numbers.

## [01]-[EXTENDSCRIPT]

`<package>` locates `dist/core` of Adobe's ExtendScript Debugger (`adobe.extendscript-debug`): the `extension` folder of the VSIX that derang installs as mise tool `http:extendscript-debug`, or of any unpacked VSIX. `ESDCore.js` and `ESTK3DebuggingProtocol.js` load in plain Node without a host or editor.

Diagnose ExtendScript failures in order:
1. Run failing snippets through `osascript` (`do javascript` or `do script`) to read reported error number and body line
2. Validate syntax with Adobe's parser (`null` on valid parse, else `{ errorText, line, col1, col2 }`):

```bash
node -e 'const c = require(process.argv[1]); const f = process.argv[2]; console.log(JSON.stringify(c.CheckSyntax(require("fs").readFileSync(f, "utf8"), f)))' "<package>/dist/core/ESDCore.js" <file>.jsx 2>/dev/null
```

3. Enumerate installed host specifiers without opening hosts:

```bash
node -e 'console.log(JSON.stringify(require(process.argv[1]).GetInstalledApplications()))' "<package>/dist/core/ESDCore.js" 2>/dev/null
```

Debug Adapter Protocol (DAP) sessions drive `ESDCore.js` and `ESTK3DebuggingProtocol.js` (under VS Code's signed helper for Illustrator):
- Open the host first (`open -g -a "<host>"`) and wait for startup before DAP `launch` or `attach`
- Adobe's bundled `adobe.extendscript-debug` runs `.jsx` and `.js` directly with launch settings `hostAppSpecifier` and `engineName`
- Custom DAP adapters over `ESDCore.js` and `ESTK3DebuggingProtocol.js` take `specifier`/`engine`, lower `.ts`/`.js` to ES3, and add `Script` scopes
- `attach` waits for the host to run a script matching breakpoint file paths; multi-engine hosts require an explicit engine (`main` in InDesign)
- Breakpoints verify once engines register them; place function stops on first body lines
- Uncaught throws stop as `exception`; read `scopes` and `exceptionInfo` without evaluating expressions (evaluation can clear throws and skip `catch`)
- Breakpoint conditions run in the host, positive integer `hitCondition` sets visit thresholds, and logpoints write via `$.writeln`
- Function frames expose `Local` scope and top-level frames expose `Script` scope (declared or assigned names) beside `Global` (`$.global`)
- Stderr lines `sandbox_extension_consume failed: 22 (Invalid argument)` are macOS warnings during host enumeration and indicate no failure
- Frames from Apple event `do javascript` return source through DAP `sourceReference` when no disk file exists

Host gates:
- Illustrator accepts debug connections only from VS Code's signed helper with `/AllowVSCodeDebuggerConnections 1` written while Illustrator is quit
- Inspect Illustrator builds under `~/Library/Preferences`:

```bash
rg -a -o '/AllowVSCodeDebuggerConnections [01]' ~/Library/Preferences/Adobe\ Illustrator\ */*/Adobe\ Illustrator\ Prefs
```

- Illustrator Beta can answer release Illustrator's specifier; open target build and verify `app.version` at a stop
- Illustrator attach timing out at `<connect/>` -> `/AllowVSCodeDebuggerConnections` disabled
- Photoshop accepts ExtendScript debug connections from Adobe tools alone (debug Photoshop scripts via UXP)
- InDesign, After Effects, Premiere Pro, and Media Encoder accept any sender
- `do javascript` starts at debug level `0`; save `$.level`, set it to `1` around `$.evalFile(new File("<file>"))`, and restore it in `finally`

## [02]-[ACROBAT]

Acrobat JavaScript exposes no agent-drivable debugger (`dbg` registers no breakpoint in Apple event bodies with empty `fileName`). Diagnose in order:
1. Run the wrapped body via `osascript` `do script` (`CARO` Apple event) to return `error.lineNumber` or stack frame line
2. Read preferences via `plutil -extract DC.JSPrefs json -o - ~/Library/Preferences/com.adobe.Acrobat.Pro.plist` (`Exceptions: [1,0]` returns throws)

Acrobat debugging facts:
- `do script` with a file argument crashes Acrobat in `CFDataGetBytePtr`; pass script text
- `debugger;` in an Apple event body blocks until `-1712`; omit `debugger;` and disable exception breaks
- `console.println` prints to a UI console hidden from callers; return diagnostic values from the body
- Folder-level scripts in `~/Library/Application Support/Adobe/Acrobat/DC/JavaScripts/` load on next host start
- `defaults` dictionary writes to `DC.JSPrefs` drop `EnableJS`; edit with `plutil` while Acrobat is quit
