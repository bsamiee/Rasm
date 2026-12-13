# [NO_REPEATED_IF_EXPRESSION]

`taraz/no-repeated-if-expression` reports one `if()` condition repeated across declarations of one rule, which one `@media` block or toggled custom property states once. Reference: [if()](https://developer.mozilla.org/en-US/docs/Web/CSS/if).

## [01]-[REPORTS]

Conditions other than `else` count once per declaration, and a condition reaching `threshold` declarations in one rule reports at its first declaration.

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
