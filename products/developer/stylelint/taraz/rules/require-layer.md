# [REQUIRE_LAYER]

`taraz/require-layer` reports styles outside the cascade layer order, so specificity alone never decides between layers. Reference: [@layer](https://developer.mozilla.org/en-US/docs/Web/CSS/@layer).

## [01]-[REPORTS]

Each message names its case:
- `unlayered` -> top-level rule outside a named `@layer`, `@keyframes` stops excluded
- `unordered` -> `@layer` block naming a layer missing from its parent's `@layer` order statement, which places it last and above every declared layer
- `fragmentedLayer` -> second `@layer` block of one layer in a stylesheet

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
