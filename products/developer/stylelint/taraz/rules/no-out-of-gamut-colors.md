# [NO_OUT_OF_GAMUT_COLORS]

`taraz/no-out-of-gamut-colors` reports colors no sRGB screen can show; browsers replace them with another color. Reference: [color-gamut](https://developer.mozilla.org/en-US/docs/Web/CSS/@media/color-gamut).

## [01]-[REPORTS]

Colors report where written, in any property, custom property, gradient, or color function. Colors stay unreported when their nearest sRGB color matches at 8 bits per channel.

`@media (color-gamut: p3)` allows Display P3 colors inside it, and `@media (color-gamut: rec2020)` allows every color. Branches of `if(media(color-gamut: p3): …)` behave the same, and custom media queries stand for their definitions. Queries must hold on wide screens alone; `not (color-gamut: p3)` and lists with `print` allow nothing wider.

The rule checks the result of a mix or relative color. When that result depends on a variable, a wide input alone says nothing about the final color. The variable's own definition still counts. In an `if()` condition joined by `or`, every alternative must require the wider gamut.

## [02]-[EXAMPLES]

Rejected:

```css
.accent { color: oklch(70% 0.25 150deg); }
```

Accepted:

```css
.accent { color: oklch(70% 0.19 150deg); }
@media (color-gamut: p3) { .accent { color: oklch(70% 0.25 150deg); } }
```
