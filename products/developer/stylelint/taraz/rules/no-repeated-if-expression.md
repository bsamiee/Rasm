# [NO_REPEATED_IF_EXPRESSION]

`taraz/no-repeated-if-expression` reports an `if()` condition repeated across properties of one block.

## [01]-[REPORTS]

Conditions reaching `threshold` distinct properties report at their first declaration. Only the opening test counts. Later branches depend on earlier outcomes, and a chain sharing its opening test needs one report. An opening `else` and a cyclic query on the property being computed contribute no count. Keep branch order and fallbacks when sharing a condition. Complete media alternatives can share an `@media` block where both outcomes and their cascade stay equivalent.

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
