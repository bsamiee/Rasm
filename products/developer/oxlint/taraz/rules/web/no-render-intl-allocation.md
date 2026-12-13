# [NO_RENDER_INTL_ALLOCATION]

`taraz/no-render-intl-allocation` reports an `Intl` formatter constructed during a component callback.

## [01]-[REASON]

Creating a formatter in `view`, `update`, or `parts` repeats locale setup whenever the callback runs. Create a stable formatter in `init` or cache formatters by locale and options outside the callback. Each call to `Function.memoize` creates a cache, and a fresh object key misses a `Map` or `WeakMap` cache on each call.

## [02]-[REFUSED]

```ts
import { Function } from 'effect';
import { Html } from 'effect/ui/html';

Html.component('a').make({
    view: (h) => Function.memoize((options: Intl.NumberFormatOptions) => new Intl.NumberFormat('en', options))(h.props.numberOptions).format(h.props.total),
});
```

## [03]-[ACCEPTED]

```ts
import { Function } from 'effect';
import { Html } from 'effect/ui/html';

const format = Function.memoize((options: Intl.NumberFormatOptions) => new Intl.NumberFormat('en', options));
Html.component('a').make({
    view: (h) => format(h.props.numberOptions).format(h.props.total),
});
```
