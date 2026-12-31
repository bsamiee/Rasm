# [REQUIRE_LAYER]

`taraz/require-layer` keeps style rules in named layers. A layer takes its place when it first appears. Each sheet can establish part of the order and introduce further names in blocks. [Layer ordering](https://drafts.csswg.org/css-cascade-5/#layer-order)

## [01]-[REPORTS]

- `unlayered` reports a style rule outside a named `@layer`. Keyframe stops are exempt.
- `redundantOrder` reports an order statement when earlier statements, blocks or unconditional `@import` layer names in the same context already establish every name. A dotted name establishes each parent. Escaped dots inside identifiers stay literal.
- `fragmentedLayer` reports adjacent blocks of the same named layer under one parent. The fix appends the second block's contents to the first in source order. A comment in its header requires a manual edit.

Conditional blocks and anonymous layers have separate contexts. Reference files can supply names without loading in the same document. Only the current sheet establishes order for this rule.

## [02]-[OPTIONS]

| [INDEX] | [OPTION]             | [VALUE] | [DEFAULT] |
| :-----: | :------------------- | :------ | :-------- |
|  [01]   | `noFragmentedLayers` | Boolean | `true`    |

## [03]-[EXAMPLES]

The second order statement adds no layer.

```css
@layer reset, components;
@layer components;
```

A later block can introduce a layer.

```css
@layer reset, components;
@layer utilities { .hidden { display: none; } }
```
