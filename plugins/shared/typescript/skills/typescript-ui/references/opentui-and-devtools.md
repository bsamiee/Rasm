# [UI_OPENTUI_AND_DEVTOOLS]

Components run in a terminal through `@effect/ui-opentui`, and `@effect/ui-devtools` reads their message log.

## [01]-[OPENTUI_TERMINAL_HOST]

Terminal components draw OpenTUI elements, and a running application ends when its renderer closes:

```ts
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/ui-devtools/DevToolsHeadless';
import { OpenTui, OpenTuiCommand, OpenTuiHost, OpenTuiSubscription } from '@effect/ui-opentui';
import { Effect, Number, Schema } from 'effect';
import { UiSchema } from 'effect/ui';

const MenuMessage = UiSchema.TaggedEnum({ Moved: { by: Schema.Int }, Left: {} });

const Menu = OpenTui.component({
    name: 'Menu',
    model: Schema.Struct({ row: Schema.Int }),
    message: MenuMessage,
}).make({
    init: () => ({ row: 0 }),
    update: {
        Moved: ($, { by }) => $.evolve({ row: Number.sum(by) }),
        Left: ($) => $.run(OpenTuiCommand.quit()),
    },
    subscriptions: () => [
        OpenTuiSubscription.shortcuts([
            { key: 'down', message: MenuMessage.Moved({ by: 1 }), repeat: true },
            { key: 'up', message: MenuMessage.Moved({ by: -1 }), repeat: true },
            { key: 'q', message: MenuMessage.Left() },
        ]),
    ],
    view: (h, { row }) => h.box(h.text(`Row ${row}`)),
});

OpenTuiHost.run(Menu, {}).pipe(Effect.provide(layer()), runMain);
```

Modules divide a terminal's output, input, and lifetime:

| [INDEX] | [MODULE]              | [CAPABILITY]                                                                 |
| :-----: | :-------------------- | :--------------------------------------------------------------------------- |
|  [01]   | `OpenTui`             | Elements for layout, text, input, selection, code, diffs, and Markdown       |
|  [02]   | `OpenTuiHost`         | `run` for a program, `mount` for a layer, `layerFromRenderer` for a renderer |
|  [03]   | `OpenTuiCommand`      | Focus, scroll, measurement, clipboard, and `quit`                            |
|  [04]   | `OpenTuiKeyboard`     | `shortcuts` as one element's `keydown` handler                               |
|  [05]   | `OpenTuiSubscription` | Keys, paste, and resize of the whole terminal                                |

## [02]-[DEVTOOLS_AND_MCP]

Each host sends its log to the inspector through one entry:

| [INDEX] | [ENTRY]                          | [HOST]                                                 |
| :-----: | :------------------------------- | :----------------------------------------------------- |
|  [01]   | `DevToolsVite.plugin` of `/node` | Vite application, with overlay, hot reload, and server |
|  [02]   | `DevTools.layer`                 | Browser page another bundler builds                    |
|  [03]   | `layer` of `/DevToolsHeadless`   | Terminal or other program without a DOM                |
|  [04]   | `DevToolsServer` of `/node`      | Server inside a development program                    |
|  [05]   | `effect-ui-devtools`             | Server from a shell, with a viewer and `/mcp`          |

- `workbench` in `DevToolsVite.plugin` serves one `Case` at a time under `/__workbench/`
- `fields` lists message and argument values that timeline rows show, and `exclude` the rows a busy message floods
- `dispatch: true` lets an agent send messages, which runs `update` and its real commands
- Pages with `document.modelContext` register the same tools through WebMCP, with a `dispatch` of their own
- `Schema.Redacted` fields reach the log, the overlay, and every tool as placeholders
