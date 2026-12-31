# [NO_REDUNDANT_REFERENCES]

`taraz/no-redundant-references` reports a `var()` fallback that immediately reads the same custom property. The lookup has the same result in both places, so one `var()` can hold the final fallback.

It also reports local custom properties that forward an unchanged parameter or independent local value. Reads can use the source directly when all local bindings and lookups are visible. Fixes keep the outer `var()` or point each read at the source and remove the local. Comments in the fallback or forwarding value require a manual edit. [CSS Variables](https://drafts.csswg.org/css-variables-2/#using-variables) · [CSS Custom Functions](https://drafts.csswg.org/css-mixins-1/#function-evaluation)

## [01]-[EXAMPLES]

Rejected:

```css
.card { width: var(--width, var(--width, 12rem)); }
@function --scale(--factor <number>) {
    --step: var(--factor);
    result: calc(var(--step) * 2);
}
```

Accepted:

```css
.card { width: var(--width, 12rem); }
@function --scale(--factor <number>) {
    result: calc(var(--factor) * 2);
}
```
