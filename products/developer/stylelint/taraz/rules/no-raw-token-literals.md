# [NO_RAW_TOKEN_LITERALS]

`taraz/no-raw-token-literals` keeps literal design values in the layers that define tokens. Use `tokenLayers: []` when a separate theme supplies all tokens. [Custom properties](https://drafts.csswg.org/css-variables-2/#defining-variables)

## [01]-[REPORTS]

The rule checks custom properties for the types in Stylelint's `value-type-custom-property-required-list`. In the absence of that rule, `types` supplies the list. Stylelint checks ordinary properties for those types.

- Color functions and easing curves report at the literal. Native color rules handle hex and named colors when enabled. System colors and keyword easings remain available.
- Relative colors can derive from tokens. The rule still checks the origin color and the arguments to `color-mix()` and `light-dark()`.
- The rule visits substitution fallbacks and the values of `if()` branches. It skips conditions, URLs, substitution names, type annotations and `@property` descriptors.

`tokenUnits` extends both ordinary and custom declarations. Map a lowercase CSS unit or `%` to property names, function names including `()`, or regular expressions. A function match includes arithmetic inside that function. Custom property names retain their case. Zero values, full percentages and box-shadow rings with zero offsets and blur stay available.

```js
export default {
    rules: {
        'taraz/no-raw-token-literals': [true, { tokenUnits: { px: ['border-radius', 'box-shadow', /^--space-/v], ms: ['transition', 'transition-duration'], '%': 'color-mix()' } }],
    },
}
```

This setting reports `border-radius: 12px` and the weight in `color-mix(in oklab, var(--ink) 40%, transparent)`. A percentage in a gradient stop and a pixel value in a query stay independent.

## [02]-[OPTIONS]

| [INDEX] | [OPTION]              | [VALUE]         | [DEFAULT]                      |
| :-----: | :-------------------- | :-------------- | :----------------------------- |
|  [01]   | `tokenLayers`         | Layer names     | `['tokens']`                   |
|  [02]   | `types`               | CSS value types | `['color', 'easing-function']` |
|  [03]   | `allowRelativeColors` | Boolean         | `true`                         |
|  [04]   | `ignoreColorSyntaxes` | `hex`, `named`  | Active native color rules      |
|  [05]   | `tokenUnits`          | Unit to patterns | `{}`                           |

## [03]-[EXAMPLES]

The defaults report both custom properties.

```css
@layer components { .card { --tint: oklch(67.75% 0.1815 288.2deg); --ease: cubic-bezier(0.2, 0, 0, 1); } }
```

A token can supply a relative color.

```css
@layer tokens { :root { --accent: oklch(67.75% 0.1815 288.2deg); } }
@layer components { .card { --tint: oklch(from var(--accent) l c h / 0.5); --ease: ease-out; } }
```
