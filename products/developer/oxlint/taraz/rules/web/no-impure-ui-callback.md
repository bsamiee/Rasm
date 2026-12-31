# [NO_IMPURE_UI_CALLBACK]

`taraz/no-impure-ui-callback` reports host reads, effect runs, and component definitions inside UI lifecycle callbacks.

## [01]-[REASON]

`update`, `view`, `head`, and `parts` run on the server and in tests. Read their model and props, and pass clock, randomness, and network results through messages or input values. Browser work belongs in an event handler, `Mount.make`, `HtmlCommand`, or `HtmlSubscription`. Defining a component in a callback or factory creates a new component on each run. Place components and constant keymaps (`HtmlKeyboard.shortcuts`) at module scope.

Timers, listeners, and network clients require a host lifetime. Starting an Effect with a runner at the end of a pipe performs work during rendering.

## [02]-[REFUSED]

```ts
import { Effect } from 'effect';
import { Html } from 'effect/ui';

Html.component('a').make({
    update: () => Effect.runSync(run),
    view: () => document.title,
});
```

## [03]-[ACCEPTED]

```ts
import { Html, HtmlKeyboard } from 'effect/ui/html';

const KEYS = HtmlKeyboard.shortcuts([{ key: 'Escape', message: Msg.Close() }]);
Html.component('a').make({
    update: (model) => model,
    view: (h) => h.div.on('keydown', KEYS),
});
```

## [04]-[OPTIONS]

`tables` maps each module path to classes and functions that parse a constant table once, like `HtmlKeyboard.shortcuts`. Building a table in `view` or `parts` parses it on every render. Default configuration leaves `tables` empty:

```json
{ "rules": { "taraz/no-impure-ui-callback": ["error", { "tables": { "<module>": ["<name>"] } }] } }
```
