# [NO_NESTED_BACKDROP_FILTER]

`taraz/no-nested-backdrop-filter` reports `backdrop-filter` under an ancestor that isolates a group, as the blur then reads that group in place of the page. Reference: [backdrop roots](https://drafts.csswg.org/filter-effects-2/#BackdropRoot).

## [01]-[REPORTS]

An ancestor isolates a group through:
- Active `backdrop-filter`, `filter`, `mask`, `clip-path` or `mix-blend-mode`
- `opacity` below 1, or a transition or animation of `opacity`
- `will-change` naming one of these properties

Nested selectors must target descendants of the ancestor. Filters on `::before` and `::after` of the ancestor isolate nothing around its children.

## [02]-[EXAMPLES]

Rejected:

```css
.panel {
    opacity: 0.9;
    .chip { backdrop-filter: blur(6px); }
}
```

Accepted:

```css
.panel {
    &::before { opacity: 0.9; }
    .chip { backdrop-filter: blur(6px); }
}
```
