# [NO_RENDER_INTL_ALLOCATION]

`taraz/no-render-intl-allocation` reports an `Intl` formatter constructed on every render.

## [01]-[REASON]

`Intl` constructors load locale data, so a formatter built inside `view`, `update`, or `parts` costs that work on every run. A formatter built at module scope, in `init`, in a cache keyed by locale, or through `Function.memoize` is built once.

## [02]-[REFUSED]

```ts
import { Html } from 'effect/ui/html';

Html.component('a').make({
    view: (h, m) => h.span(new Intl.NumberFormat('en').format(m)),
});
```

## [03]-[ACCEPTED]

```ts
import { Html } from 'effect/ui/html';

const format = new Intl.NumberFormat('en');
Html.component('a').make({
    view: (h, m) => h.span(format.format(m)),
});
```
