# [NO_DUPLICATE_RULE_BODIES]

`taraz/no-duplicate-rule-bodies` reports adjacent variants that repeat a block or its entire leading portion. Their selectors must differ by one state, attribute value or BEM modifier. Independent selectors can use identical declarations. It also reports copied functions after resolving parameter and local names by position, including declarations under matching `@media` and `@supports` conditions.

## [01]-[REASON]

Share declarations through a selector list that keeps each selector's specificity. Keep any later overrides after the shared block, in the same cascade context.

Preserve declaration order, importance, layers, scopes, and selector fallbacks. A later substitution can hide `revert-rule`, so a suffix with a substitution keeps its prefix. Separate calls to `random()` and `random-item()` can produce different values. When sharing a function body, preserve defaults, syntax types, and the parameter names used for inheritance.

Fixes join the selectors into the earlier rule and keep later overrides in their own rule. Comments that a fix could discard require a manual edit. Copied functions also require one because callers can name either function.

## [02]-[REFUSED]

```css
.card:hover {
    display: grid;
    gap: var(--space);
}

.card:focus {
    display: grid;
    gap: var(--space);
    grid-auto-flow: column;
}
```

## [03]-[ACCEPTED]

```css
.card:hover,
.card:focus {
    display: grid;
    gap: var(--space);
}

.card:focus {
    grid-auto-flow: column;
}
```
