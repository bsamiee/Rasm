---
name: mod-ui
description: "Use when building, changing, or reviewing a Claude Code mod's interface on @rasm/claude-mods, covering where each site draws, who reads it, how rows, panes, asks, tools, and themes compose, templates, and the preview of every surface"
---

# [SAZANDEH_MOD_UI]

Mods are hooks modules the engine loads from a plugin. On `@rasm/claude-mods` a mod is one value: `new Mod({ ... })` declares its services, tools, commands, agent types and drawing, `registerMod(on, options, mod)` registers them, and each further hook is the engine's own `on(...)` with a body `runHook` runs as an Effect. The engine's `plugin-authoring` skill holds the raw `$` API, its JSX examples, and colors; translate its examples to `ModElement` values and library services before using one.

Rules binding every mod this skill builds:
- `$` goes from a hook straight into `runHook`, and every engine call goes through a library service
- Faults go to the debug log through `Effect.logWarning`, never a toast, status line, or transcript row
- No plugin status line: no `StatusLine` row of the mod's facts and no `$.ui.status`
- Band Buttons take no `hotkey`
- Program text an agent reads (`deny`, `context`, notes, tool results) is report lines

[REFERENCES]:
- [01]-[PANES](references/panes.md): Panes and panels, their placement, keys, drawing, and closing
- [02]-[PROMPT](references/prompt.md): Band rows, cells, footer rows, and the composer around the prompt
- [03]-[TRANSCRIPT](references/transcript.md): Engine rows of the transcript and placed rows
- [04]-[MODEL](references/model.md): Asks, notices, and the channels the model reads
- [05]-[THEMES](references/themes.md): Themes, backdrop scenes, and underlays
- [06]-[EVENTS](references/events.md): Hooks and what the validator accepts, budgets, declared tools, commands, agent types, and services
- [07]-[PREVIEW](references/preview.md): Building a scratch mount and reading the preview of every surface

[TEMPLATES]:
- [01]-[PANE](templates/pane.ts): List pane of tool calls with sections, empty state, and widget glance, and a form filtering it as the person types
- [02]-[ABOVE_PROMPT](templates/above-prompt.ts): Band row fitted to its width, a press opening its pane at that row, `+N` overflow, a hint tail
- [03]-[ASK](templates/ask.ts): One decision before a tool call, an answer remembered per host, its refusal text, and evidence above the dialog
- [04]-[TRANSCRIPT](templates/transcript.ts): Call-row line, turn total with a placed row where no surface draws it, and fenced report table
- [05]-[RUNNER_TOOL](templates/runner-tool.ts): Model-callable tool and slash command starting the mod's own hidden agent type

[SCRIPTS]:
- [01]-[PREVIEW](scripts/preview.py): Validates a built mod, paints it in both terminal layouts, mounts its sites on every surface, and reports

[ASSETS]:
- [01]-[MOD_UI](assets/mod-ui.html): Wireframes, mockups, and tables of every site, state, and reader, standalone in light and dark
- [02]-[PAGES](assets/pages/): One PNG per figure of `mod-ui.html`, named by figure id

## [01]-[PLACEMENT]

Sites around a fullscreen terminal session; the main screen seats a pane inline above the band and raises no `BesidePrompt` or `Underlay`:

```text
┌─ transcript ───────────────────────────────────────┬─ dock ─────────────────┐
│ Welcome, InfoNotice                         toasts │ Pane, from 110 columns │
│ UserMessage                                        │   tab row: title       │
│ AssistantMessage, CodeBlock                        │   body: draw           │
│ ToolUse > ToolResult, ToolGroup, ToolProgress      │   window: scroll       │
│ CommandOutput                                      │                        │
│ TurnDuration                                       │                        │
│ Placed: row at the transcript's end                │                        │
│ Spinner                                            │                        │
│ AskUserQuestion: tree over the engine's dialog     │                        │
├────────────────────────────────────────────────────┤                        │
│ AbovePrompt band: one row per plugin           [-] │                        │
│ > composer (Engine.prompt)            BesidePrompt │                        │
│ StatusLine, AgentRow                               │                        │
│ PromptHint, tail                       SessionMode │                        │
└─ Underlay: beneath the whole window ───────────────┴────────────────────────┘
  desktop, mobile: Backdrop scene behind the conversation
  desktop: ContextMenu on right-click, Pane as a widget
```

Surfaces raise different sites, each component's declaration naming where, and a site a surface never raises needs a second home there:

| [INDEX] | [SITE]                                                                             | [RAISED_ON]                  |
| :-----: | :--------------------------------------------------------------------------------- | :--------------------------- |
|  [01]   | `AbovePrompt`, `AbovePromptList`, `Pane`, `Placed`, `AskUserQuestion`              | Every surface                |
|  [02]   | `ToolUse`, `ToolResult`, `ToolGroup`, `CommandOutput`, `AgentRow`                  | Every surface                |
|  [03]   | `UserMessage`, `AssistantMessage`                                                  | Every surface                |
|  [04]   | `PromptHint`                                                                       | Terminal, desktop, mobile    |
|  [05]   | `Spinner`                                                                          | Terminal, desktop, VS Code   |
|  [06]   | `SessionMode`                                                                      | Terminal, desktop            |
|  [07]   | `CommandRow`                                                                       | Terminal, desktop            |
|  [08]   | `BesidePrompt`, `BesidePromptList`                                                 | Terminal fullscreen, desktop |
|  [09]   | `CodeBlock`, `TurnDuration`, `ToolProgress`, `Welcome`, `InfoNotice`, `StatusLine` | Terminal                     |
|  [10]   | `Ask`, `Placeholder`                                                               | Terminal                     |
|  [11]   | `Underlay`, `UnderlayList`                                                         | Terminal fullscreen          |
|  [12]   | `ContextMenu`                                                                      | Desktop                      |
|  [13]   | `Backdrop`                                                                         | Desktop, mobile              |

## [02]-[READERS]

Every site draws for the person alone, and the model reads a fact only when the mod also writes it to a model channel:
- Person: render rows, panes, placed rows, the band, toasts, notifications, themes, sounds
- Model: `tool.call` `deny` and `result`, `context` after a result, `prompt.context` blocks, `prompt.section`, `Engine.session.append` and `send`
- Rewrites of transcript rows change the drawing alone, and the stored row stays what the model reads
- Asks answer the plugin, and the model learns the answer only from what the hook then returns

## [03]-[COMPOSITION]

One `Mod` value declares everything the library registers, and `register` adds the hooks only this mod needs:

```ts
class Calls extends Context.Service<Calls>()('<package>/<path>/Calls', { make: SubscriptionRef.make(0) }) {
    static readonly layer = Layer.effect(this, this.make);
}

const mod = new Mod({
    layer: Calls.layer, // services every hook, tool and row reads
    toolkit,            // optional Effect Toolkit of model-callable tools
    commands,           // optional slash commands: spec less name, plus run
    agents,             // optional agent types: definition less name, plus isOffered
    render: {
        state: Stream.unwrap(Calls.useSync(SubscriptionRef.changes)),
        PromptHint: (_e, calls, next) => next({ tail: `${calls} calls` }),
    },
});

const register = (on: On, options: PluginOptions) => {
    registerMod(on, options, mod);
    on('tool.call', ($, e, next) => runHook($, mod, next, (proceed) => Effect.andThen(Calls.use(SubscriptionRef.update(Number.increment)), proceed(e))));
};
```

[MOD]:
- `registerMod` comes first in `register`, and its hooks stand outside every later hook of the mod
- `proceed(e)` runs the plugins beneath and the engine, `proceed({ ...e, field })` rewrites what they see, and an answer without it answers for them
- `options` are the values of the plugin's `userConfig`, and `Config` reads each by name in any layer or hook
- One runtime serves the mod: it builds at the first hook that runs and closes when the plugin unloads or the session ends

[STATE]:
- One service owns a `SubscriptionRef`, hooks and handlers write it, and `render.state` streams it (`SubscriptionRef.changes`)
- Each distinct value redraws every site the plugin draws, so no row reads services and no timer redraws
- `Stream.zipLatestWith` joins services into one state, as `templates/pane.ts` joins calls with a filter
- Before the first value every row passes `next()`, and a stream that ends keeps its last value until the runtime ends

[ROWS]:
- Rows are `(e, state, next) => Effect<ModElement | RenderElement>`:
  - `next()` passes, and `next({ prop })` rewrites
  - `Effect.map(next(), (row) => Box[row, mine])` decorates, and an own tree replaces
- Render hooks hear only components the `render` record names, so a component left out costs the engine nothing
- Engine nodes from `next()` stand once in a tree, as any child
- Components with a plugin among their props (`Placed`, `Backdrop`) draw only the mod's own instances
- Per-plugin sites (`AbovePrompt`, `BesidePrompt`, `Pane`, `ContextMenu`, `Underlay`) hear only the mod's own instances
- Failed rows log `message="component render failed"` with `component` and `request` annotations and draw `next()`
- Rows past their budget are skipped, and the engine interrupts a row when a newer dispatch supersedes it

[ELEMENTS]:
- `ModElement` from `@rasm/claude-mods/session/element` holds one constructor per engine element: `ModElement.Box({ children: [...] })`
- Cases hold each surface's props, and `children` takes one child or a list
- Handlers (`onPress`, `onSubmit`, `onInput`, `onSelect`, `onLinkPress`) are Effects, and the services they read become the tree's type (`ModElement<Ui>`)
- Handlers run inside the engine's press, input, or select, with the services of the mod
- Handler failures log `message="element handler failed"` with `element`, `component`, `requestId`, and `surface`
- `Button` takes a `label`, or children of strings and `Text` alone, and its type requires an `onPress`
- `key` sits on `Box`, `Button`, `Input`, `Select`, never `Text`, and every list row takes one, so a redraw keeps the ring and a scroll finds it
- Elements missing from a surface's table draw as a fragment (a column `Box` of their children), never a refusal, as `Raster` off the terminal
- `Text` `wrap: 'truncate-end'` cuts to the width its layout gives, so no label is cut by hand

[TYPES]:
- Trees joining handlers of two services name both at the element holding them: `ModElement.Box<Calls | Ui>({ ... })`
- Branches of `next()` and an own tree inside `Service.use` or `Effect.flatMap` move into `Effect.gen` or state the union:
  - `Effect.Effect<ModElement | RenderElement, ModError>`
- Log lines are a fixed subject and `Effect.annotateLogs` values, never an interpolated subject:
  - `Effect.logWarning('ask failed', cause).pipe(Effect.annotateLogs({ url }))`

## [04]-[STEPS]

Build from the smallest site that carries the fact, and add a site only when the fact outgrows it:
1. Pick each fact's reader and lifetime in `references/model.md`: a person's glance, decision, or lasting view, or a model's fact
2. Lay out the plugin kit of `references/preview.md`: `hooks/register.ts` binds `const register = (on: On, options: PluginOptions) => { ... }` and ends `export { register }`
3. Write the state owner: one service with a `SubscriptionRef` and a `static readonly layer`, written by the hooks that observe the facts
4. Draw one row:
   - Decoration of an engine row (`references/transcript.md`, `templates/transcript.ts`)
   - Band row (`references/prompt.md`, `templates/above-prompt.ts`)
5. Move a list that outgrows one row into a pane opened by a band press (`references/panes.md`, `templates/pane.ts`)
6. Ask a decision only the person holds with `Ui.ask`, and answer the hook with it (`references/model.md`, `templates/ask.ts`)
7. Declare tools, commands and agent types the mod serves (`references/events.md`, `templates/runner-tool.ts`)
8. Set a theme only on the person's ask, previewed before it stays (`references/themes.md`)
9. Preview the built mod on every surface (`references/preview.md`)

Templates compile against the library; a template that fails is a library change to answer, never a template to delete.

## [05]-[ASSETS]

`assets/mod-ui.html` opens in any browser and holds its text, tables, and figures by id; `assets/pages/<id>.png` is the same figure as one picture:

| [INDEX] | [ID]             | [OPEN_FOR]                                                                    |
| :-----: | :--------------- | :---------------------------------------------------------------------------- |
|  [01]   | `readers`        | Which call or tree reaches the person alone, which reaches the model          |
|  [02]   | `wf1`            | Transcript rows and their states: tool rows, placed rows, onScreen, fallbacks |
|  [03]   | `wf2`            | Prompt area: band, cell, footer rows, spinner, asks, composer calls           |
|  [04]   | `wf3`            | Docked and inline panes: elements, focus, close origins, scroll, underlay     |
|  [05]   | `wf4`            | Main screen, desktop, VS Code, mobile, OS notifications, the raised matrix    |
|  [06]   | `mk1` to `mk4`   | Whole session moments with every mod element tagged                           |
|  [07]   | `ideas-calls`    | Which call for which message, idea cards per call, and model channel rules    |
|  [08]   | `ideas-surfaces` | Placement map, idea cards per component, and model-facing answers             |

Figures show the engine's `$` calls by name; a mod reaches each through the library service its reference names.
