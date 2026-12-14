# [REQUIRE_LAYER]

`taraz/require-layer` keeps style rules in named cascade layers and checks blocks against the declared layer order. [Cascade layers](https://drafts.csswg.org/css-cascade-5/#layer-order)

## [01]-[REPORTS]

- `unlayered` reports a style rule outside a named `@layer`. Keyframe stops are exempt
- `unordered` reports a named block missing from its parent's unconditional `@layer` order
- `fragmentedLayer` reports a layer reopened in the same enclosing context. Layers can open independently in separate conditional blocks

Fixes append an `unordered` layer to the preceding order statement, unless a conditional block makes the order of missing layers ambiguous. They join fragmented blocks when their selectors differ, no conditional block opens the layer between them, and no moved block holds `@layer` or `@property`. An unlayered rule needs a layer its author picks.

## [02]-[OPTIONS]

| [INDEX] | [OPTION]             | [VALUE] | [DEFAULT] |
| :-----: | :------------------- | :------ | :-------- |
|  [01]   | `noFragmentedLayers` | Boolean | `true`    |

## [03]-[EXAMPLES]

Rejected:

```css
@layer reset, components;
.card { padding: 1rem; }
@layer utilities { .hidden { display: none; } }
```

Accepted:

```css
@layer reset, components, utilities;
@layer components { .card { padding: 1rem; } }
@layer utilities { .hidden { display: none; } }
```
