# [NO_OUT_OF_GAMUT_COLORS]

`taraz/no-out-of-gamut-colors` reports a color no sRGB screen can show, which each browser replaces with another one. Reference: [color-gamut](https://developer.mozilla.org/en-US/docs/Web/CSS/@media/color-gamut).

## [01]-[REPORTS]

Colors report where they are written, in any property, custom property, gradient or color function. A color stays unreported when its nearest sRGB color is the same at 8 bits per channel.

`@media (color-gamut: p3)` allows colors of Display P3 inside it, and `@media (color-gamut: rec2020)` allows every color. A branch of `if(media(color-gamut: p3): …)` does the same, and a custom media query stands for its definition. The query has to hold on wide screens alone, so `not (color-gamut: p3)` and a list with `print` allow nothing more.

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
