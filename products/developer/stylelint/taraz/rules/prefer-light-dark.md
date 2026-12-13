# [PREFER_LIGHT_DARK]

`taraz/prefer-light-dark` reports light and dark copies of a color or image for adaptation to each element's `color-scheme`. [CSS Color Level 5](https://drafts.csswg.org/css-color-5/#light-dark)

## [01]-[REPORTS]

Each message names its case:
- `scheme` -> `prefers-color-scheme` in media blocks or `if()` values selecting a color or image
- `pair` -> `--<name>-light` and `--<name>-dark` each declaring one color or image, with no existing `--<name>` in their block

OS preferences can still select layout and resource imports. A feature query testing `light-dark()` can retain a media fallback. Variable-only pairs convey no type.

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
