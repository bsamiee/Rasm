# [SCRIPTS]

ExtendScript and Acrobat JavaScript run in their host's own engine, where a failure answers with its line and no UXP session exists.

## [01]-[EXTENDSCRIPT]

`<package>` names the folder holding `dist/core` of Adobe's ExtendScript Debugger extension (`adobe.extendscript-debug`): an installed copy at `~/.vscode/extensions/adobe.extendscript-debug-<version>`, or the `extension` folder of its unpacked VSIX. Its core loads in plain Node with no host and no editor.

Failures read in order:
1. `execute_script` of server `atelier` with the failing body answers the error number, message, line, and source line, the line counted in the body sent
2. Syntax check with Adobe's parser, `null` for a clean parse, else `errorText`, `line`, `col1`, and `col2`:

```bash
node -e 'const c = require(process.argv[1]); const f = process.argv[2]; console.log(JSON.stringify(c.CheckSyntax(require("fs").readFileSync(f, "utf8"), f)))' "<package>/dist/core/ESDCore.js" <file>.jsx 2>/dev/null
```

3. `node -e 'console.log(JSON.stringify(require(process.argv[1]).GetInstalledApplications()))' "<package>/dist/core/ESDCore.js" 2>/dev/null` lists each installed host's `specifier` (`<app>-<version>`) and name, launching none

Stops run through server `debugger` language `extendscript`, a Debug Adapter Protocol adapter over `<package>/dist/core`:
- `session` `launch` with `program` and `settings` `{"specifier": "<specifier>"}` runs a `.jsx` file as written, or a `.js` or `.ts` file lowered to ES3 with its map
- Lowered programs keep their own lines in breakpoints, frames, and the thrown line
- `session` `attach` with `settings` `{"specifier": "<specifier>"}` holds breakpoints for scripts the host runs later, keyed by the file path the engine names each script by
- `specifier` takes a value of step 3, and `settings` `engine` names one engine where a host runs more than one, as the attach then fails listing every engine name
- `Cannot find module` at launch or attach -> neither the program's project nor the client's depends on the adapter package
- Breakpoints read `bound` once the engine lists them, and a breakpoint on a function's first line stands in for a function breakpoint
- Uncaught throws stop as `exception` with their message, and a run then ends naming the thrown line
- Conditions and hit counts run in the host, and logpoints print through `$.writeln` into the session output
- Function frames hold scope `Local`, and top-level frames scope `Script`, the names their source declares or assigns, with the host's under `Global`
- Output lines `sandbox_extension_consume failed: 22 (Invalid argument)` are macOS warnings as Adobe's core lists installed apps, and no call failed
- Frames of a body sent by `do javascript` name the script by a number and give its source by reference

Host gates:
- Illustrator answers debug messages only from VS Code's signed helper, under `/AllowVSCodeDebuggerConnections 1` written with Illustrator quit
- `rg -a -o '/AllowVSCodeDebuggerConnections [01]' ~/Library/Preferences/Adobe\ Illustrator\ */*/Adobe\ Illustrator\ Prefs` reads that preference per build
- Illustrator attach timing out at `<connect/>` -> preference off, or the adapter running outside `ELECTRON_RUN_AS_NODE=1 "<VS Code helper>"`
- `<VS Code helper>` is `<VS Code>.app/Contents/Frameworks/Code Helper (Plugin).app/Contents/MacOS/Code Helper (Plugin)`, and plain Node never passes the gate
- Photoshop answers Adobe's own tools alone, so its scripts take UXP sessions
- InDesign, After Effects, Premiere Pro, and Media Encoder answer any sender
- `do javascript` runs code at debug level 0, which passes every breakpoint, so a body sets `$.level = 1` before `$.evalFile(new File("<file>"))` to stop in `<file>`

## [02]-[ACROBAT]

Acrobat JavaScript takes no debugger an agent drives: `dbg` registers no breakpoint in a body sent by Apple event, as the body's `fileName` is empty. Failures read in order:
1. `execute_script` of server `atelier` with the failing body returns the thrown line of the body
2. `plutil -extract DC.JSPrefs json -o - ~/Library/Preferences/com.adobe.Acrobat.Pro.plist` prints `EnableJS`, `EnableDebugger`, `ConsoleOpen`, `ConsoleInput`, `EnableMenuItems`, `SaveBreakpoints`, and `Exceptions`, and `Exceptions` at 0 lets a throw return to the caller

Facts:
- `do script` with a file parameter crashes Acrobat in `CFDataGetBytePtr`, so a script file goes as text
- `debugger;` in a body run by Apple event holds the event until `-1712`, so agent bodies carry none and exception breaks stay off
- `console.println` writes to a window only a person sees, so a body returns its values
- Folder-level scripts in `~/Library/Application Support/Adobe/Acrobat/DC/JavaScripts/` load at the next launch
- `defaults` dictionary edits of `DC.JSPrefs` drop `EnableJS`, so edits go through `plutil` with Acrobat quit
