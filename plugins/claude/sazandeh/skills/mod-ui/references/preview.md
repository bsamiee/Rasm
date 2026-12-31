# [PREVIEW]

`scripts/preview.py` runs a built mod beside a recorder plugin and reports what each surface drew, called, and refused, as report lines.

## [01]-[MOUNT]

Templates and draft modules become mod bundles in a scratch kit `<kit>`, a folder git ignores, never committed:
1. Kit: `<kit>/` holding these files:
   - `.claude-plugin/plugin.json` (`name`, `version`, `description`)
   - `hooks/hooks.json` (`{ "modules": ["./register.ts"] }`)
   - `hooks/register.ts`, the module
   - `package.json` (`name`, `private`, `type: module`)
   - `vite.config.ts` with `export default defineConfig({ plugins: [modVite()] })`
2. Dependencies: `<kit>/node_modules` holding `@rasm/claude-mods`, its peers, and `vite`, installed there or linked from a folder holding them
3. Build: `vite build <kit>` writes `<kit>/dist` and fails where `claude plugin validate` refuses it, a missing `author` staying a warning
4. Preview: `uv run --no-config --locked --script scripts/preview.py <kit>/dist [--step KIND:VALUE]...`
5. Delete the kit once the report is read

`modVite` from `@rasm/claude-mods/plugin/vite.node` splits the bundle as the validator reads it (the mod's modules, one library chunk, one chunk per JSON module), copies `package.json` `files`, and adds the parser for mods that use `Bash.layer()`.

Sessions started with `CLAUDE_CODE_PLUGIN_DIR_WATCH=1` and `--plugin-dir <kit>` write the engine's declarations to `<kit>/.claude-plugin/types`, which type the kit in an editor.

States reached only past auto mode take one matched allow per tool before the `registerMod` call in the kit module's `register`, as validate refuses an unmatched `tool.check` beside another hook on it in one bundle:

```ts
on('tool.check', { tool: 'Bash' }, () => ({ decision: 'allow' }));
on('tool.check', { tool: 'Agent' }, () => ({ decision: 'allow' }));
```

Built mod plugins take their bundle folder in place of a kit.

## [02]-[RUN]

`preview.py <bundle> [--step KIND:VALUE]... [--layout fullscreen|main]... [--empty-layout] [--size COLUMNS ROWS] [--limit SECONDS] [--watch SESSION]`:

| [INDEX] | [STEP]               | [EFFECT]                                                                     |
| :-----: | :------------------- | :--------------------------------------------------------------------------- |
|  [01]   | `type:<text>`        | Types the text and Enter: a prompt, or `/<command>`                          |
|  [02]   | `key:<tmux keys>`    | Sends keys (`C-x Tab`, `Enter`, `Down`, `Escape`) through the control client |
|  [03]   | `call:<tool> <json>` | Has the fake model call the tool with that input on the next turn            |
|  [04]   | `say:<text>`         | Has the fake model reply the text, a JSON string body (`\n`, `\u0060`)       |
|  [05]   | `wait:<regex>`       | Waits for a debug-log line matching the pattern                              |
|  [06]   | `resize:<c> <r>`     | Resizes the terminal                                                         |

- Both layouts run by default, at 120x40; `--size 160 40` docks panes and raises `BesidePrompt` in fullscreen, 110 columns being the dock's floor
- `--limit` bounds each step, and a step under an animation or a dialog reads `unsettled`
- `--empty-layout` skips the terminal and runs validate, mount, and session alone, about 5 s
- `--watch <session>` shows each terminal run in a read-only pane of that Zellij session, created in the background when absent
- Fake model replies answer each `call:` and `say:` step once, in step order, and every other request with `PREVIEW-REPLY`, spending no tokens
- Steps typed while a call runs join that call's result message, and each still gets its own answer
- Agents read their prompt as a step, so `call:Agent {"prompt":"call:Bash {…}","run_in_background":true}` runs a call inside a background agent
- Each such step holds its own call, running beside the others
- `say:` reaches rows of a reply's own words (`CodeBlock`, `AssistantMessage`), backticks written `\u0060`, as typed ones reached the model unmatched
- Auto mode's check gets no usable answer from the fake model, so a call it checks reads `Not run`
- `echo` runs under auto mode, and `ping`, `find /`, and `tail -f` take the kit's allow
- `sleep` moves to the background at its timeout or when a step types a message
- Calls held running are `ping -c <seconds> 127.0.0.1` under the allow
- Plugin names join the work folder's path, and tmux sockets sit there under short names, so long plugin names run

## [03]-[STAGES]

Each stage owns one kind of evidence:

| [INDEX] | [STAGE]    | [EVIDENCE]                                                                                          |
| :-----: | :--------- | :-------------------------------------------------------------------------------------------------- |
|  [01]   | `validate` | Engine errors and warnings with every field                                                         |
|  [02]   | `live`     | Terminal paint per layout: changed rows with style runs, recorded draws and calls, debug-log lines  |
|  [03]   | `mount`    | `claude plugin test` of each site on each surface that raises it, and a press of every keyed Button |
|  [04]   | `session`  | Headless session attached as desktop, VS Code, and mobile: trees, pushes, refusals                  |
|  [05]   | `trees`    | Mount and session trees grouped, `same as live` where they equal the terminal's                     |
|  [06]   | `model`    | Request count and bytes, and the mod's strings found in request bodies                              |

- Mount and session ask each component a row drew or rewrote live, on every surface the engine's own declarations raise it on
- `--empty-layout` runs have no live draws, so mount and session ask every raised component with empty props
- Trees opening with `<engine` are `next()` passed through: the row had no state worth drawing at mount
- `reads:` under `model` lists the mod's strings a request held, the check that a person-only drawing stayed out of requests
- `session.append` rows holding `message.role` reach the model, others stay person-only

## [04]-[VERDICT]

Subject lines read `preview <name>: passed|failed faults=<n> seconds=<s>`:
- Faults are `error:`, `warn:`, `refused`, and `fault` lines, `load: none`, and `log debug:` lines of the mod holding `level=WARN` or `hook failed:`
- Runs exit 1 on a validation refusal, a load failure, or any fault, and 130 on interrupt
- `render hook skipped: returned a Button without an onPress function` is a fault validate passes; the engine then draws its own site
- `ui.render hook failed: timeout` is a row past its budget
- `message="component render failed"` with `component` and `request` is a row that failed and drew `next()`
- Out of reach: desktop, VS Code, and mobile paint, images, kitty keys, OS notifications, sound, mouse, and hover, where trees stand for paint
- Runs keep to a folder of their own, the Claude Code profile included, and the next run deletes the folder a killed one left
