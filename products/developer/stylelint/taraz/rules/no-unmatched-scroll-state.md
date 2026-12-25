# [NO_UNMATCHED_SCROLL_STATE]

`taraz/no-unmatched-scroll-state` reports an unnamed `@container scroll-state()` query when no element declares `container-type: scroll-state`, as the query then never matches. Reference: [scroll state queries](https://developer.mozilla.org/en-US/docs/Web/CSS/CSS_conditional_rules/Container_scroll-state_queries).

## [01]-[REPORTS]

The container can sit in the stylesheet or in one of its Stylelint `referenceFiles`. Queries that name a container stay unreported.

## [02]-[EXAMPLES]

Rejected:

```css
@container scroll-state(stuck: top) { .bar { opacity: 0.9; } }
```

Accepted:

```css
.sticky { container-type: scroll-state; }
@container scroll-state(stuck: top) { .bar { opacity: 0.9; } }
```
