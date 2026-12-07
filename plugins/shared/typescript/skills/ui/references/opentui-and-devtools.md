# [UI_OPENTUI_AND_DEVTOOLS]

Terminal UI applications with `@effect/ui-opentui` and DevTools overlay, headless forwarding, workbench, and MCP setup with `@effect/ui-devtools`.

## [01]-[OPENTUI_TERMINAL_HOST]

| [INDEX] | [MODULE]              | [CAPABILITY]                                                                                     |
| :-----: | :-------------------- | :----------------------------------------------------------------------------------------------- |
|  [01]   | `OpenTui`             | `component`, `vocabulary`, `ref`, layout (`box`, `scrollbox`, `lineNumber`), text                |
|  [02]   | `OpenTui` (tags)      | `span`, `b`, `i`, `u`, `a`, `input`, `textarea`, `select`, `tabSelect`, `slider`, `code`, `diff` |
|  [03]   | `OpenTui` (extra)     | `markdown`, `asciiFont`, `br` void elements                                                      |
|  [04]   | `OpenTuiHost`         | `run`, `mount`, `mountEffect`, `makeHost`, `layer`, `layerFromRenderer`                          |
|  [05]   | `OpenTuiCommand`      | `focus`, `blur`, `scrollTo`, `scrollBy`, `measure`, `quit`, clipboard commands                   |
|  [06]   | `OpenTuiKeyboard`     | `shortcuts` declarative key-binding table mapper                                                 |
|  [07]   | `OpenTuiSubscription` | Global `onKeyPress`, `onKeyRelease`, `onPaste`, `onResize`, and `shortcuts` subscriptions        |

- Build terminal applications with `OpenTui.component` and run the root via `OpenTuiHost.run(App, props)` piped into `NodeRuntime.runMain`

## [02]-[DEVTOOLS_AND_MCP]

| [INDEX] | [IMPORT_PATH]                          | [EXPORTS]                        | [ROLE]                                                   |
| :-----: | :------------------------------------- | :------------------------------- | :------------------------------------------------------- |
|  [01]   | `@effect/ui-devtools`                  | `DevTools`, `Inspector`          | Browser iframe overlay, timeline, and time travel        |
|  [02]   | `@effect/ui-devtools/DevToolsHeadless` | `layer`, `layerWebSocket`        | Subpath-only log forwarder for OpenTUI and non-DOM hosts |
|  [03]   | `@effect/ui-devtools/node`             | `DevToolsServer`, `DevToolsVite` | Loopback HTTP/WS/MCP server (`4774`) and Vite dev plugin |
|  [04]   | `effect-ui-devtools` (CLI bin)         | Standalone server binary         | Serves read-only viewer and `/mcp` for headless apps     |

- Mount `DevToolsVite.plugin({ workbench, overlay, hot, dispatch, size, fields })` in Vite dev config to run `DevToolsServer` on `127.0.0.1:4774`
- `DevToolsVite.plugin` serves `/__workbench/` for isolated `Case` views, preserves compatible Models across reloads, and exposes `/mcp`
- Import headless forwarding exclusively from `@effect/ui-devtools/DevToolsHeadless`, avoiding browser overlay imports on non-DOM hosts
- `DevToolsServer` binds strictly to `127.0.0.1`, rejects `/mcp` requests with an `Origin` header, and leaves `dispatch` disabled by default
- `DevTools.layer` registers WebMCP (`document.modelContext`) read tools (`effect_ui_*`) by default; pass `webMcp: false` or `{ dispatch: true }`
- Protect tokens, passwords, and PII inside Models and messages with `Schema.Redacted`; `exclude` hides rows without redacting later Model diffs
- Use `typescript:debugging` for live timeline inspection, time travel, and MCP troubleshooting workflows

```ts
import * as NodeRuntime from '@effect/platform-node/NodeRuntime';
import * as DevToolsHeadless from '@effect/ui-devtools/DevToolsHeadless';
import { OpenTui, OpenTuiHost } from '@effect/ui-opentui';
import { Effect, Schema } from 'effect';

const App = OpenTui.component({
    name: 'StatusApp',
    model: Schema.Struct({}),
    message: Schema.Never,
}).make({
    init: () => ({}),
    update: ($) => $.model,
    view: (h) => h.text('Ready'),
});

const main = OpenTuiHost.run(App, {}).pipe(Effect.provide(DevToolsHeadless.layer()));

NodeRuntime.runMain(main);
```
