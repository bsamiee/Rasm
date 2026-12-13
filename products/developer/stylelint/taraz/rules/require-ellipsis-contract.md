# [REQUIRE_ELLIPSIS_CONTRACT]

`taraz/require-ellipsis-contract` reports `text-overflow: ellipsis` without the declarations that make text truncate. Reference: [text-overflow](https://developer.mozilla.org/en-US/docs/Web/CSS/text-overflow).

## [01]-[REPORTS]

Ellipsis declarations report each missing part:
- `overflow` or `overflow-inline` set to `hidden` or `clip` on the element
- `white-space: nowrap` or `pre`, `text-wrap` or `text-wrap-mode: nowrap`, or `line-clamp`, on the element or an enclosing rule

Takes no options.

## [02]-[EXAMPLES]

Rejected:

```css
.title { text-overflow: ellipsis; }
```

Accepted:

```css
.title { overflow: hidden; white-space: nowrap; text-overflow: ellipsis; }
```
