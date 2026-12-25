# [NO_OVERFLOWING_GRID_TRACKS]

`taraz/no-overflowing-grid-tracks` reports grid tracks that overflow their container at narrow sizes, and `stylelint --fix` rewrites each one. Reference: [minmax()](https://developer.mozilla.org/en-US/docs/Web/CSS/minmax).

## [01]-[REPORTS]

Grid track properties (`grid-template-*`, `grid-auto-*`, `grid`, `grid-template`) and each `if()` branch inside them report:
- `fr` track outside `minmax()` -> `minmax(0, <track>)`, as a bare `fr` track takes its content's min-content size as its minimum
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

Fixed:

```css
.grid { grid-template-columns: minmax(0, 1fr) minmax(0, 2fr); }
.cards { grid-template-columns: repeat(auto-fill, minmax(min(100%, 240px), 1fr)); }
```
