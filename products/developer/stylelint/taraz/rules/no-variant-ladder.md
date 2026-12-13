# [NO_VARIANT_LADDER]

`taraz/no-variant-ladder` reports sibling rules that repeat declarations for selector variants outside token layers.

## [01]-[REPORTS]

Attribute and BEM variants report after `minVariants` distinct values share `minSharedProperties` standard properties at `minSimilarity`, at most one `display` value, and no interactive pseudo-class. Parameterize declarations with custom properties, `if()`, typed `attr()`, or relative colors.

Index variants report when `minRun` distinct indices assign different numeric values to one property. Use `sibling-index()` when the selector counts every sibling of the styled element and one linear formula fits the values. Preserve the matched indices, including gaps. Type-specific indices and other sequences share declarations through custom properties while preserving their selectors.

## [02]-[OPTIONS]

| [INDEX] | [OPTION]              | [VALUE]                             | [DEFAULT]    |
| :-----: | :-------------------- | :---------------------------------- | :----------- |
|  [01]   | `minVariants`         | Integer from 2                      | `3`          |
|  [02]   | `minSharedProperties` | Integer from 1                      | `2`          |
|  [03]   | `minSimilarity`       | Number from 0 to 1                  | `0.8`        |
|  [04]   | `minRun`              | Distinct indices from 2              | `3`          |
|  [05]   | `includeNthOfType`    | Boolean, adds `:nth-of-type()` runs | `false`      |
|  [06]   | `tokenLayers`         | Layer names                         | `['tokens']` |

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
