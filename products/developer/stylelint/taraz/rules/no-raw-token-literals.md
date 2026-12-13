# [NO_RAW_TOKEN_LITERALS]

`taraz/no-raw-token-literals` reports literal color and design-token values in custom properties declared outside token layers, so components derive values from tokens. Reference: [custom properties](https://developer.mozilla.org/en-US/docs/Web/CSS/Using_CSS_custom_properties).

## [01]-[REPORTS]

Custom property declarations outside the token layers (and their sub-layers, `tokens.color`) report each literal of a guarded type:
- Color functions (`oklch()`, `rgb()`) -> reported
- Hex and named colors -> reported unless their native Stylelint rule handles them or an option exempts them
- Relative colors (`oklch(from var(--accent) l c h)`) -> accepted while `allowRelativeColors` holds
- System colors and color keywords, `color-mix()` and `light-dark()` over tokens -> accepted, their literal arguments checked
- Values of other guarded types (`easing-function` by default) -> reported
- Substitution fallbacks from `var()`, `env()`, or `attr()` and value arms from `if()` -> checked
- URL arguments, substitution names and types, and `if()` conditions -> skipped

Guarded types come from the primary option of core rule `value-type-custom-property-required-list` when the config sets it, and from `types` otherwise.

## [02]-[OPTIONS]

| [INDEX] | [OPTION]              | [VALUE]         | [DEFAULT]                      |
| :-----: | :-------------------- | :-------------- | :----------------------------- |
|  [01]   | `tokenLayers`         | Layer names     | `['tokens']`                   |
|  [02]   | `types`               | CSS value types | `['color', 'easing-function']` |
|  [03]   | `allowRelativeColors` | Boolean         | `true`                         |
|  [04]   | `ignoreColorSyntaxes` | `hex`, `named`  | Active native color rules      |

## [03]-[EXAMPLES]

Rejected:

```css
@layer components { .card { --tint: oklch(67.75% 0.1815 288.2deg); --ease: cubic-bezier(0.2, 0, 0, 1); } }
```

Accepted:

```css
@layer tokens { :root { --accent: oklch(67.75% 0.1815 288.2deg); } }
@layer components { .card { --tint: oklch(from var(--accent) l c h / 0.5); --ease: ease-out; } }
```
