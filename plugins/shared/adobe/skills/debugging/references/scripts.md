# [SCRIPTS]

ExtendScript and Acrobat JavaScript run in host engines outside UXP.

## [01]-[EXTENDSCRIPT]

`<package>` is the `extension` folder of Adobe's ExtendScript Debugger VSIX (`adobe.extendscript-debug`), and its `dist/core` modules load in plain Node without a host or editor:

```bash
curl -fsSL 'https://adobe.gallery.vsassets.io/_apis/public/gallery/publisher/adobe/extension/extendscript-debug/latest/assetbyname/Microsoft.VisualStudio.Services.VSIXPackage' \
    | bsdtar -xf - -C '<dir>' extension
```

Diagnose ExtendScript failures in order:
1. Run failing snippets through `osascript` (`do javascript` or `do script`) to read reported error number and body line
2. Validate syntax with Adobe's parser (`null` on valid parse, else `{ errorText, line, col1, col2 }`):

```bash
node -e 'const [, core, file] = process.argv; console.log(JSON.stringify(require(core).CheckSyntax(fs.readFileSync(file, "utf8"), file)))' "<package>/dist/core/ESDCore.js" <file>.jsx 2>/dev/null
```

3. Enumerate installed host specifiers without opening hosts:

```bash
node -e 'console.log(JSON.stringify(require(process.argv[1]).GetInstalledApplications()))' "<package>/dist/core/ESDCore.js" 2>/dev/null
```

Debug Adapter Protocol (DAP) sessions send debugger XML through `sendDebugRequest` of `ESDCore.js` (under VS Code's signed helper for Illustrator):
- DAP `launch` and `attach` follow a finished host start (`open -g -a "<host>"`)
- Adobe's bundled `adobe.extendscript-debug` runs `.jsx` and `.js` directly with launch settings `hostAppSpecifier` and `engineName`
- `attach` waits for the host to run a script matching breakpoint file paths; multi-engine hosts require an explicit engine (`main` in InDesign)
- Breakpoints stop where a statement starts, so one on a blank or comment line moves to the next statement, and one the engine lacks answers unverified with a `message`
- `this` lists in the top frame alone, the one frame whose receiver the engine reports reliably
- Uncaught throws stop as `exception`, where `scopes` and `exceptionInfo` read safely and an evaluation can clear the throw and skip `catch`
- Breakpoint conditions run in the host, positive integer `hitCondition` sets visit thresholds, and logpoints write via `$.writeln`
- Function frames expose a `Local` scope beside `Global` (`$.global`)
- Stderr lines `sandbox_extension_consume failed: 22 (Invalid argument)` are macOS warnings during host enumeration
- Frames from Apple event `do javascript` return source through DAP `sourceReference` when no disk file exists

Host gates:
- Illustrator accepts debug connections only from VS Code's signed helper with `/AllowVSCodeDebuggerConnections 1` written while Illustrator is quit
- Each Illustrator build states its setting under `~/Library/Preferences`:

```bash
rg -a -o '/AllowVSCodeDebuggerConnections [01]' ~/Library/Preferences/Adobe\ Illustrator\ */*/Adobe\ Illustrator\ Prefs
```

- Illustrator Beta can answer release Illustrator's specifier, so `app.version` at a stop names the build
- Illustrator attach timing out at `<connect/>` -> `/AllowVSCodeDebuggerConnections` disabled
- Photoshop accepts ExtendScript debug connections from Adobe tools alone (debug Photoshop scripts via UXP)
- InDesign, After Effects, Premiere Pro, and Media Encoder accept any sender
- `do javascript` starts at debug level `0`, and `$.level = 1` around `$.evalFile(new File("<file>"))` enables stops until `finally` restores it

## [02]-[ACROBAT]

Acrobat JavaScript exposes no agent-drivable debugger (`dbg` registers no breakpoint in Apple event bodies with empty `fileName`). Diagnose in order:
1. Run the wrapped body via `osascript` `do script` (`CARO` Apple event) to return `error.lineNumber` or stack frame line
2. Read preferences via `plutil -extract DC.JSPrefs json -o - ~/Library/Preferences/com.adobe.Acrobat.Pro.plist` (`Exceptions: [1,0]` returns throws)

Acrobat debugging facts:
- `do script` takes script text, and a file argument crashes Acrobat in `CFDataGetBytePtr`
- `debugger;` or an enabled exception break in an Apple event body blocks until error `-1712`
- `console.println` prints to a UI console hidden from callers, so diagnostic values return from the body
- Folder-level scripts in `~/Library/Application Support/Adobe/Acrobat/DC/JavaScripts/` load on next host start
- `plutil` edits `DC.JSPrefs` while Acrobat is quit, as `defaults` dictionary writes drop `EnableJS`
