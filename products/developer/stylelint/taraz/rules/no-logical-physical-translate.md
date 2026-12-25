# [NO_LOGICAL_PHYSICAL_TRANSLATE]

`taraz/no-logical-physical-translate` reports rules that place an element on the logical inline axis and translate it on the physical horizontal axis, which inverts in right-to-left writing. Reference: [CSS logical properties](https://developer.mozilla.org/en-US/docs/Web/CSS/CSS_logical_properties_and_values).

## [01]-[REPORTS]

Rules report a nonzero horizontal `translate` value or `translate()`, `translateX()`, or `translate3d()` argument under one of these placements:
- `inset-inline`, `inset-inline-start`, or `inset-inline-end` other than `auto` or a global keyword -> horizontal percentage translation
- Class or attribute selector ending in `inline-start` or `inline-end` -> any nonzero horizontal translation

Explicit `:dir()` selectors and matching overrides for the same transform property cover the movement. Overrides must reach the base selector and its conditional scope. Takes no options.

A sign set under `:dir()` reaches the element from the document root, or from the host in a shadow stylesheet. The rule finds `:root` or `:host` as a selector of its own in a list, `:is()` and `:where()` included. A numeric value on the element itself shadows the inherited sign.

## [02]-[EXAMPLES]

Rejected:

```css
.tip { inset-inline-start: 50%; translate: -50% 0; }
```

Accepted:

```css
.tip { inset-inline-start: 50%; translate: -50% 0; &:dir(rtl) { translate: 50% 0; } }
:root:dir(rtl) { --dir: -1; }
.hint { inset-inline-start: 50%; transform: translateX(calc(var(--dir) * -50%)); }
```
