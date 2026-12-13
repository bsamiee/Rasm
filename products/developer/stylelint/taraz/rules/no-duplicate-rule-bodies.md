# [NO_DUPLICATE_RULE_BODIES]

`taraz/no-duplicate-rule-bodies` reports adjacent style rules that repeat a declaration block or start with the same declarations. It also reports copied functions after resolving parameter and local names by position, including declarations under matching `@media` and `@supports` conditions.

## [01]-[REASON]

Share declarations through a selector list that keeps each selector's specificity. Keep any later overrides after the shared block, in the same cascade context.

Preserve declaration order, importance, layers, scopes, and selector fallbacks. Keep declarations that a later `revert-rule` can roll back together. When sharing a function body, preserve defaults, syntax types, and the parameter names used for inheritance.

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
