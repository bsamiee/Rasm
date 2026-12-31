# [PREFER_SHORT_FUNCTIONS]

`taraz/prefer-short-functions` reports a function call that a shorter spelling equals, and `stylelint --fix` writes the shorter one. Reference: [value serialization](https://drafts.csswg.org/cssom-1/#serializing-css-values).

## [01]-[REPORTS]

| [INDEX] | [CALL]                                               | [EQUAL]                                                |
| :-----: | :--------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | `linear-gradient(to bottom, …)`, `180deg`, `0.5turn` | `linear-gradient(…)`                                   |
|  [02]   | `linear-gradient(to bottom in oklab, …)`             | `linear-gradient(in oklab, …)`                         |
|  [03]   | `max(A, min(B, C))`                                  | `clamp(A, B, C)`                                       |
|  [04]   | `cubic-bezier()` with the points of a keyword        | `linear`, `ease`, `ease-in`, `ease-out`, `ease-in-out` |
|  [05]   | `steps(1, start)`, `steps(1, end)`                   | `step-start`, `step-end`                               |
|  [06]   | `steps(4, end)`                                      | `steps(4)`                                             |
|  [07]   | `scale(x, x)`                                        | `scale(x)`                                             |
|  [08]   | `translate(x, 0)`                                    | `translate(x)`                                         |

`repeating-linear-gradient()` drops the same directions. Numbers and units compare by value, so `180.0DEG` equals `180deg`.

Calls stay unreported where the shorter spelling can give another value:
- `min(C, max(A, B))` -> returns `C` when the limits cross, where `clamp(A, B, C)` returns `A`
- `max(var(--floor), min(B, C))` -> the variable can hold more than one argument
- `scale(random(1, 2), random(1, 2))` -> each argument takes its own random value. Two calls to a custom function can do the same

The rule skips feature tests, style comparisons and the custom properties they compare. Calls with a comment in the removed text report without a fix. A keyword replacement keeps a space where it would join the next token.

## [02]-[EXAMPLES]

Rejected:

```css
.card {
    background-image: linear-gradient(to bottom, var(--start), var(--end));
    inline-size: max(16rem, min(50%, 40rem));
    transition-timing-function: cubic-bezier(0.42, 0, 1, 1);
}
```

Fixed:

```css
.card {
    background-image: linear-gradient(var(--start), var(--end));
    inline-size: clamp(16rem, 50%, 40rem);
    transition-timing-function: ease-in;
}
```
