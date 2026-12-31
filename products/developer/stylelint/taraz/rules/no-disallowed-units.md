# [NO_DISALLOWED_UNITS]

`taraz/no-disallowed-units` reports units by property in document and Shadow DOM stylesheets. Shadow DOM selectors activate a policy that excludes root font metrics by default. [CSS Values and Units Level 4](https://drafts.csswg.org/css-values-4/#font-relative-lengths)

## [01]-[REPORTS]

Each message names its case:
- `rejectedDecl` -> declaration unit its property row rejects, the primary table in document stylesheets and `isolated` in Shadow DOM ones
- `rejectedQuery` -> container size query in a Shadow DOM stylesheet using a unit of the `isolated` table

[Media queries](https://drafts.csswg.org/mediaqueries-5/#units) resolve font units against initial values. The page's font settings cannot change their thresholds. The rule skips feature tests and style comparisons inside values.

## [02]-[OPTIONS]

Primary option takes `true` or a table of property patterns to rejected units, `true` taking `{ "/^(font|font-size|line-height)$/i": ["px"] }`.

| [INDEX] | [OPTION]           | [VALUE]                                                                 | [DEFAULT]                    |
| :-----: | :----------------- | :---------------------------------------------------------------------- | :--------------------------- |
|  [01]   | `isolated`         | Table of property patterns to rejected units                            | All root font-relative units |
|  [02]   | `mode`             | `replace` or `merge` with the primary table                             | `replace`                    |
|  [03]   | `ignoreProperties` | Literal strings or `/pattern/flags` expressions matching property names | `[]`                         |

## [03]-[EXAMPLES]

Rejected in a document stylesheet:

```css
.title { font-size: 16px; }
```

Rejected in a Shadow DOM stylesheet:

```css
:host { padding: 1rem; }
@container (width >= 40rem) { .box { padding: 8px; } }
```

Accepted in a Shadow DOM stylesheet:

```css
:host { font-size: 14px; padding: 0.5em; }
@media (width >= 40rem) { .box { padding: 8px; } }
```
