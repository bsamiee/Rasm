# [SCRIPTS]

ExtendScript and Acrobat JavaScript run in their host's own engine, where a failure answers with its line and no UXP session exists.

## [01]-[EXTENDSCRIPT]

`<package>` names the folder holding `dist/core` of Adobe's ExtendScript Debugger extension (`adobe.extendscript-debug`): an installed copy at `~/.vscode/extensions/adobe.extendscript-debug-<version>`, or the `extension` folder of its unpacked VSIX. Its core loads in plain Node with no host and no editor.

Failures read in order:
1. Run the failing body through `execute_script` of server `atelier`; errors name the line in the body sent
2. Syntax check with Adobe's parser, `null` for a clean parse, else `errorText`, `line`, `col1`, and `col2`:

```bash
node -e 'const c = require(process.argv[1]); const f = process.argv[2]; console.log(JSON.stringify(c.CheckSyntax(require("fs").readFileSync(f, "utf8"), f)))' "<package>/dist/core/ESDCore.js" <file>.jsx 2>/dev/null
```

3. List installed hosts by `specifier` and name without opening them:

```bash
node -e 'console.log(JSON.stringify(require(process.argv[1]).GetInstalledApplications()))' "<package>/dist/core/ESDCore.js" 2>/dev/null
```

Stops run through `session` language `extendscript`, which runs Adobe's core under VS Code's signed helper:
- Open the host through `applications` of server `atelier` and wait for startup before starting either session
- `session` `launch` with `program` and `settings` `{"specifier": "<specifier>"}` runs a `.jsx` file as written
- Launch lowers `.js` and `.ts` to ES3 and maps breakpoints, frames, and thrown lines to source
- `session` `attach` with `specifier` waits for the host to run a script under the breakpoint's file path
- When the adapter requires an engine, set `settings.engine` to a listed name. InDesign's default engine is `main`
- Breakpoints read `bound` once the engine lists them, and a breakpoint on a function's first line stands in for a function breakpoint
- Uncaught throws stop as `exception`; a launched script then exits with code 1 and prints the thrown line
- At exception stops, use `read` `scopes` and `read` `exception`; Adobe's evaluator can clear a pending throw and skip its `catch` block
- Conditions run in the host; a positive integer `hit` sets the visit threshold, and logpoints write through `$.writeln`
- Function frames hold scope `Local`, and top-level frames scope `Script`, the names their source declares or assigns, with the host's under `Global`
- Output lines `sandbox_extension_consume failed: 22 (Invalid argument)` are macOS warnings as Adobe's core lists installed apps, and no call failed
- Frames of a body sent by `do javascript` give its source by reference when no disk path exists

Host gates:
- Illustrator answers debug messages only from that helper, under `/AllowVSCodeDebuggerConnections 1` written with Illustrator quit
- Read each build's preference under `~/Library/Preferences`:

```bash
rg -a -o '/AllowVSCodeDebuggerConnections [01]' ~/Library/Preferences/Adobe\ Illustrator\ */*/Adobe\ Illustrator\ Prefs
```

- Illustrator Beta can accept the same specifier Adobe's core lists for the release app; open the intended build and read `app.version` at a stop
- Illustrator attach timing out at `<connect/>` -> preference off
- Photoshop answers Adobe's own tools alone, so its scripts take UXP sessions
- InDesign, After Effects, Premiere Pro, and Media Encoder answer any sender
- `do javascript` starts at debug level 0; save `$.level`, set it to 1 for `$.evalFile(new File("<file>"))`, then restore it in `finally`

## [02]-[ACROBAT]

Acrobat JavaScript takes no debugger an agent drives: `dbg` registers no breakpoint in a body sent by Apple event, as the body's `fileName` is empty. Failures read in order:
1. `execute_script` of server `atelier` with the failing body returns the thrown line of the body
2. `plutil -extract DC.JSPrefs json -o - ~/Library/Preferences/com.adobe.Acrobat.Pro.plist` reads preferences; `Exceptions: [1,0]` lets a throw return

Facts:
- `do script` with a file parameter crashes Acrobat in `CFDataGetBytePtr`, so a script file goes as text
- `debugger;` in a body run by Apple event holds the event until `-1712`, so agent bodies carry none and exception breaks stay off
- `console.println` writes to a window only a person sees, so a body returns its values
- Folder-level scripts in `~/Library/Application Support/Adobe/Acrobat/DC/JavaScripts/` load at the next launch
- `defaults` dictionary edits of `DC.JSPrefs` drop `EnableJS`, so edits go through `plutil` with Acrobat quit
