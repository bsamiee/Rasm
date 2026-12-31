# [NO_REPEATED_VARIANT_RULES]

`taraz/no-repeated-variant-rules` reports sibling rules that repeat declarations for selector variants outside token layers.

## [01]-[REPORTS]

Attribute and BEM variants report when two or more properties use one value together and that value changes across variants. The sequence of properties, priorities and shared values must align. Each variant can choose independent values for the same property names. Keywords such as `start` depend on their property and stay separate. Different display modes, interactive states and negated tests stay separate.

A sequence of `:nth-child()` or `:nth-last-child()` positions reports when the property on the selected element follows one exact linear formula with a finite decimal step. Positions can have gaps. A sequence of `50ms`, `0.1s` and `150ms` at positions 1 through 3 becomes `calc(0.05s * sibling-index())`. Reverse positions use `calc(sibling-count() - sibling-index() + 1)`. [Sibling functions](https://drafts.csswg.org/css-values-5/#sibling-index)

Irregular sequences and ancestor positions keep their separate declarations. Type-specific positions count siblings of one type. With `includeNthOfType`, these can report shared values across properties once they reach `minRun`.

Fixes join adjacent single-declaration rules into a selector list that preserves the matched positions. Custom properties, shadow sheets, comments and separated rules require a manual edit.

## [02]-[OPTIONS]

| [INDEX] | [OPTION]           | [VALUE]                                        | [DEFAULT]    |
| :-----: | :----------------- | :--------------------------------------------- | :----------- |
|  [01]   | `minRun`           | Distinct indices from 2                        | `3`          |
|  [02]   | `includeNthOfType` | Boolean, adds forward and reverse type indices | `false`      |
|  [03]   | `tokenLayers`      | Layer names                                    | `['tokens']` |

## [03]-[EXAMPLES]

These variants repeat a measurement.

```css
.btn--sm { padding: var(--small); gap: var(--small); }
.btn--lg { padding: var(--large); gap: var(--large); }
```

Each variant can supply the measurement once.

```css
.btn--sm { --space: var(--small); }
.btn--lg { --space: var(--large); }
.btn { padding: var(--space); gap: var(--space); }
```
