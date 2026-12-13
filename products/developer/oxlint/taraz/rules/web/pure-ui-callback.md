# [PURE_UI_CALLBACK]

`taraz/pure-ui-callback` reports host reads, effect runs, and component definitions inside UI lifecycle callbacks.

## [01]-[REASON]

`update`, `view`, `head`, and `parts` also run on the server and in tests. Read their model and props, and pass clock, randomness, and network results through messages or input values. Browser work belongs in an event handler, `Mount.make`, `HtmlCommand`, or `HtmlSubscription`. A component defined in a callback or factory creates a new component on each run, so components and constant keymaps (`HtmlKeyboard.shortcuts`) sit at module scope.

Timers, listeners and network clients need a host lifetime. Starting an Effect with a runner at the end of a pipe also performs work during rendering.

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
