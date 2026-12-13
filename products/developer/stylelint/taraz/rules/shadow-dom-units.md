# [SHADOW_DOM_UNITS]

`taraz/shadow-dom-units` reports units by property in document stylesheets and in Shadow DOM stylesheets, which hold `:host` or `::slotted` selectors and resolve root-relative units against the page in place of the component. Reference: [:host](https://developer.mozilla.org/en-US/docs/Web/CSS/:host).

## [01]-[REPORTS]

Each message names its case:
- `rejectedDecl` -> declaration unit its property row rejects, the primary table in document stylesheets and `isolated` in Shadow DOM ones
- `rejectedQuery` -> `@media` or `@container` prelude in a Shadow DOM stylesheet using a unit of the `isolated` table

## [02]-[OPTIONS]

Primary option takes `true` or a table of property patterns to rejected units, `true` taking `{ "/^(font|font-size|line-height)$/i": ["px"] }`.

| [INDEX] | [OPTION]           | [VALUE]                                                                 | [DEFAULT]                    |
| :-----: | :----------------- | :---------------------------------------------------------------------- | :--------------------------- |
|  [01]   | `isolated`         | Table of property patterns to rejected units                            | `{ "/.*/": ["rem", "rlh"] }` |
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
@media (width >= 40rem) { .box { padding: 8px; } }
```

Accepted in a Shadow DOM stylesheet:

```css
:host { font-size: 14px; padding: 0.5em; }
```
