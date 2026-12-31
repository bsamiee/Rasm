# [REQUIRE_ELLIPSIS_OVERFLOW]

`taraz/require-ellipsis-overflow` reports `text-overflow: ellipsis` without a non-visible overflow policy on the styled element. [Text overflow](https://drafts.csswg.org/css-overflow-3/#text-overflow)

## [01]-[REPORTS]

An ellipsis can appear directly, in an `if()` result or in a substitution fallback. The rule follows those values and ignores the condition being tested.

Wrapping text can overflow when a word is too long. Clipped and scrollable inline overflow support ellipsis. A scrollable block axis makes visible inline overflow compute to `auto`.

Physical and logical declarations share an axis after writing mode resolves. Substitutions and declarations with uncertain cascade priority can leave inline overflow unresolved. Keyframes use overflow from the animated element.

## [02]-[EXAMPLES]

Rejected:

```css
.title { text-overflow: ellipsis; }
```

Accepted:

```css
.title { overflow-inline: clip; text-overflow: ellipsis; }
```
