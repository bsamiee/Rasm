# [PREFER_LIGHT_DARK]

`taraz/prefer-light-dark` reports light and dark copies of a color that one `light-dark()` value states, so the color follows the `color-scheme` the theme sets. Reference: [light-dark()](https://developer.mozilla.org/en-US/docs/Web/CSS/color_value/light-dark).

## [01]-[REPORTS]

Each message names its case:
- `scheme` -> `prefers-color-scheme` media feature, which reads the operating system setting in place of the page `color-scheme`
- `pair` -> `--<name>-light` and `--<name>-dark` color custom properties in one rule

Takes no options.

## [02]-[EXAMPLES]

Rejected:

```css
:root { --ink-light: oklch(20% 0 0); --ink-dark: oklch(95% 0 0); }
@media (prefers-color-scheme: dark) { .a { color: var(--ink-dark); } }
```

Accepted:

```css
:root { color-scheme: light dark; --ink: light-dark(oklch(20% 0 0), oklch(95% 0 0)); }
.a { color: var(--ink); }
```
