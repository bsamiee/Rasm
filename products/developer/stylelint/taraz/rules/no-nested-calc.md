# [NO_NESTED_CALC]

`taraz/no-nested-calc` reports `calc()` written directly inside another math function in declarations and at-rule preludes, and `stylelint --fix` removes the inner `calc()`. Reference: [CSS Values calc syntax](https://drafts.csswg.org/css-values-4/#calc-syntax).

## [01]-[REPORTS]

Math functions (`calc()`, `min()`, `max()`, `clamp()`, and the rest) take calc sums directly, so the fix rewrites by position:
- `calc()` filling a whole argument -> its contents
- `calc()` inside a longer expression -> its contents in parentheses

Takes no options.

## [02]-[EXAMPLES]

Rejected:

```css
.a { inline-size: clamp(10rem, calc(50% - 2rem), 40rem); }
.b { padding: calc(1rem + calc(2vw * 2)); }
```

Fixed:

```css
.a { inline-size: clamp(10rem, 50% - 2rem, 40rem); }
.b { padding: calc(1rem + (2vw * 2)); }
```
