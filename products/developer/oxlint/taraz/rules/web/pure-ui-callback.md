# [PURE_UI_CALLBACK]

`taraz/pure-ui-callback` reports browser reads, effect runs, and component definitions inside UI lifecycle callbacks.

## [01]-[REASON]

`update`, `view`, `head`, and `parts` also run on the server and in tests, so they read only their model and props. Browser reads move to `Mount.make`, `HtmlCommand`, or `HtmlSubscription`, and effects return as a `Command`, a `Subscription`, or a message. A component defined in a callback or factory is a new component on each run and loses its state, so components and constant keymaps (`HtmlKeyboard.shortcuts`) sit at module scope.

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
