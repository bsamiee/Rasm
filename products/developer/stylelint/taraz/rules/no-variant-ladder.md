# [NO_VARIANT_LADDER]

`taraz/no-variant-ladder` reports runs of near-identical rules that differ by one variant value, which one parameterized rule replaces. Reference: [if()](https://developer.mozilla.org/en-US/docs/Web/CSS/if).

## [01]-[REPORTS]

Sibling rules outside the token layers report in 2 cases:
- `attribute` -> `minVariants` rules of one selector varying an attribute value (`[data-tone="info"]`) or BEM modifier (`.btn--sm`)
- `nthChild` -> `minRun` rules of one selector varying a `:nth-child()` index, each assigning a different numeric value to one property

Attribute variants share `minSharedProperties` standard properties at a `minSimilarity` share, one `display` value, and no interactive pseudo-class.

Attribute runs take custom-property hooks, `if()`, typed `attr()`, or relative colors, and index runs take one rule over `sibling-index()`.

## [02]-[OPTIONS]

| [INDEX] | [OPTION]              | [VALUE]                             | [DEFAULT]    |
| :-----: | :-------------------- | :---------------------------------- | :----------- |
|  [01]   | `minVariants`         | Integer from 2                      | `3`          |
|  [02]   | `minSharedProperties` | Integer from 1                      | `2`          |
|  [03]   | `minSimilarity`       | Number from 0 to 1                  | `0.8`        |
|  [04]   | `minRun`              | Integer from 2                      | `3`          |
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
