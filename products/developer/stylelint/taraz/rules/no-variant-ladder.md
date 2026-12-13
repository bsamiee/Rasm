# [NO_VARIANT_LADDER]

`taraz/no-variant-ladder` reports sibling rules that repeat declarations for selector variants outside token layers.

## [01]-[REPORTS]

Attribute and BEM variants report when distinct values repeat the same sequence of standard properties and priorities. Property order preserves shorthand precedence. Variants with different display modes or interactive pseudo-classes can represent distinct layouts. Parameterize repeated declarations with custom properties, `if()`, typed `attr()`, or relative colors.

Index variants report when `minRun` distinct positive positions assign different numeric values to one property at the same cascade priority. A linear progression over `:nth-child()` can use `sibling-index()`. Use `calc(sibling-count() - sibling-index() + 1)` for `:nth-last-child()`. Preserve matched indices, including gaps. Type-specific indices, positions on ancestors, and other sequences can share declarations through custom properties.

## [02]-[OPTIONS]

| [INDEX] | [OPTION]           | [VALUE]                                        | [DEFAULT]    |
| :-----: | :----------------- | :--------------------------------------------- | :----------- |
|  [01]   | `minRun`           | Distinct indices from 2                        | `3`          |
|  [02]   | `includeNthOfType` | Boolean, adds forward and reverse type indices | `false`      |
|  [03]   | `tokenLayers`      | Layer names                                    | `['tokens']` |

## [03]-[EXAMPLES]

Rejected:

```css
.btn--sm { padding: 4px; font-size: 12px; }
.btn--md { padding: 8px; font-size: 14px; }
.btn--lg { padding: 12px; font-size: 16px; }
```

Accepted:

```css
.badge[data-tone="info"] { --tone: var(--info); }
.badge[data-tone="warn"] { --tone: var(--warn); }
.badge[data-tone="danger"] { --tone: var(--danger); }
.badge { background: var(--tone); }
```
