# [NO_OVERFLOWING_GRID_TRACKS]

`taraz/no-overflowing-grid-tracks` reports tracks whose minimum can overflow a narrow grid. The rule leaves the minimum to the author because changing it changes the layout. See [flexible lengths](https://drafts.csswg.org/css-grid-2/#fr-unit).

## [01]-[REPORTS]

Grid track properties (`grid-template-*`, `grid-auto-*`, `grid`, `grid-template`) and each `if()` branch inside them report:
- A bare `fr` track has an automatic minimum. Write `minmax(auto, 1fr)` to keep it explicit or `minmax(0, 1fr)` to allow shrinking below it
- Fixed minimum inside an `auto-fill` or `auto-fit` `repeat()` -> `min(100%, <minimum>)`, as a minimum wider than the container overflows it

Flexible tracks stay unreported inside `minmax()`, `fit-content()`, and line names. Checks follow tracks and auto-repeat minima through `if()` and fallbacks in `var()`, `env()`, and `attr()`. A math expression reports as a fixed minimum when it evaluates to a positive length.

## [02]-[OPTIONS]

| [INDEX] | [OPTION]          | [VALUE]                                                                 | [DEFAULT]             |
| :-----: | :---------------- | :---------------------------------------------------------------------- | :-------------------- |
|  [01]   | `axes`            | `columns`, `rows`                                                       | `['columns', 'rows']` |
|  [02]   | `ignoreSelectors` | Literal strings or `/pattern/flags` expressions matching rule selectors | `[]`                  |

## [03]-[EXAMPLES]

Rejected:

```css
.grid { grid-template-columns: 1fr 2fr; }
.cards { grid-template-columns: repeat(auto-fill, minmax(240px, 1fr)); }
```

These tracks can shrink with the grid.

```css
.grid { grid-template-columns: minmax(0, 1fr) minmax(0, 2fr); }
.cards { grid-template-columns: repeat(auto-fill, minmax(min(100%, 240px), 1fr)); }
```
