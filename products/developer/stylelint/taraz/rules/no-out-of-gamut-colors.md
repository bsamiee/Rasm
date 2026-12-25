# [NO_OUT_OF_GAMUT_COLORS]

`taraz/no-out-of-gamut-colors` reports a color no sRGB screen can show, which each browser replaces with another one. Reference: [color-gamut](https://developer.mozilla.org/en-US/docs/Web/CSS/@media/color-gamut).

## [01]-[REPORTS]

Colors report where they are written, in any property, custom property, gradient or color function. A color stays unreported when its nearest sRGB color is the same at 8 bits per channel.

`@media (color-gamut: p3)` allows colors of Display P3 inside it, and `@media (color-gamut: rec2020)` allows every color. Colors that read a custom property have no value of their own, and the property reports where it is set.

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
