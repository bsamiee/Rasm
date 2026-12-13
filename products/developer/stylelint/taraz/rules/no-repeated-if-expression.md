# [NO_REPEATED_IF_EXPRESSION]

`taraz/no-repeated-if-expression` reports an `if()` condition repeated across properties of one block.

## [01]-[REPORTS]

Conditions reaching `threshold` distinct properties report at their first declaration. Branches after `else` and cyclic queries of a property during its own computation contribute no count. Reuse an element's custom property to store the test result and keep branch order and fallbacks. Complete media alternatives can share an `@media` block where both outcomes and their cascade stay equivalent.

## [02]-[OPTIONS]

| [INDEX] | [OPTION]    | [VALUE]        | [DEFAULT] |
| :-----: | :---------- | :------------- | :-------- |
|  [01]   | `threshold` | Integer from 2 | `3`       |

## [03]-[EXAMPLES]

Rejected:

```css
.card {
    padding: if(media(width >= 40rem): 2rem; else: 1rem);
    gap: if(media(width >= 40rem): 1.5rem; else: 1rem);
    font-size: if(media(width >= 40rem): 1.25rem; else: 1rem);
}
```

Accepted:

```css
.card {
    padding: 1rem;
    gap: 1rem;
    font-size: 1rem;
    @media (width >= 40rem) { padding: 2rem; gap: 1.5rem; font-size: 1.25rem; }
}
```
