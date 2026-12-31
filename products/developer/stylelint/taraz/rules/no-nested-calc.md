# [NO_NESTED_CALC]

`taraz/no-nested-calc` reports redundant `calc()` wrappers inside math functions and `calc-size()` in declarations and at-rule preludes. See [CSS calculation syntax](https://drafts.csswg.org/css-values-4/#calc-syntax) and [intrinsic size calculations](https://drafts.csswg.org/css-sizing-4/#calc-size).

## [01]-[REPORTS]

Math functions take calc sums directly. A complete sum that fills an argument can drop its wrapper. Existing parentheses group a single operand. In other positions, the fix keeps parentheses around the sum to preserve precedence and contain runtime substitutions such as `var()`.

The rule leaves feature tests, [style queries](https://drafts.csswg.org/css-conditional-5/#style-container) and the custom properties they compare intact. Removing a wrapper can change a token comparison.

## [02]-[EXAMPLES]

Rejected:

```css
.a { inline-size: clamp(10rem, calc(50% - 2rem), 40rem); }
.b { padding: calc(1rem + calc(2vw * 2)); }
.c { block-size: calc-size(auto, (calc(size + 1rem))); }
```

Fixed:

```css
.a { inline-size: clamp(10rem, 50% - 2rem, 40rem); }
.b { padding: calc(1rem + (2vw * 2)); }
.c { block-size: calc-size(auto, (size + 1rem)); }
```
