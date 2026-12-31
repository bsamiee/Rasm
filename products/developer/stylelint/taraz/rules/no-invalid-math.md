# [NO_INVALID_MATH]

`taraz/no-invalid-math` reports a sum of a number and a value with a unit inside a math function, which makes browsers drop the whole declaration. Reference: [type checking](https://drafts.csswg.org/css-values-4/#determine-the-type-of-a-calculation).

## [01]-[REPORTS]

Each math function reports the first such sum it holds, at the sum itself. A zero needs a unit as well, and `pi`, `e` and `infinity` are numbers.

An arithmetic expression in a media query still counts. Feature tests can deliberately use unsupported syntax. The rule leaves those tests and style query comparisons alone.

Sums that hold `var()`, `env()`, `attr()`, a color channel or `sibling-index()` stay unreported, as their type comes later. The rule checks numbers alone, so `1px + 2s` and `min(1px, 2)` pass.

## [02]-[EXAMPLES]

Rejected:

```css
.a { inline-size: calc(100% - 2); padding: max(1rem, calc(1vw + 0)); }
```

Accepted:

```css
.a { inline-size: calc(100% - 2px); padding: max(1rem, 1vw); line-height: calc(1 + 0.5); }
```
