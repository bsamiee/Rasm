# [NO_DUPLICATE_RULE_BODIES]

`taraz/no-duplicate-rule-bodies` reports adjacent style rules that repeat a declaration block or start with the same declarations. It also reports custom functions with equivalent signatures and results after resolving parameter names by position.

## [01]-[REASON]

Share declarations through a selector list that keeps each selector's specificity. Keep any later overrides after the shared block, in the same cascade context.

The rule preserves declaration order and importance. It leaves separate layers, scopes, browser-specific selectors, and rules separated by other statements alone. Custom functions keep distinct defaults, syntax types, and free references.

## [02]-[REFUSED]

```css
.card {
    display: grid;
    gap: var(--space);
}

.banner {
    display: grid;
    gap: var(--space);
    grid-auto-flow: column;
}
```

## [03]-[ACCEPTED]

```css
.card,
.banner {
    display: grid;
    gap: var(--space);
}

.banner {
    grid-auto-flow: column;
}
```
