# [NO_LOGICAL_PHYSICAL_TRANSLATE]

`taraz/no-logical-physical-translate` reports rules that place an element on the logical inline axis and translate it on the physical horizontal axis, which inverts in right-to-left writing. Reference: [CSS logical properties](https://developer.mozilla.org/en-US/docs/Web/CSS/CSS_logical_properties_and_values).

## [01]-[REPORTS]

The rule looks for a nonzero horizontal percentage in `translate`, `translate()`, `translateX()` or `translate3d()` beside an active `inset-inline`, `inset-inline-start` or `inset-inline-end`. An explicit vertical or sideways writing mode puts the inline axis on the vertical axis. Class and attribute names alone establish no placement.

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
