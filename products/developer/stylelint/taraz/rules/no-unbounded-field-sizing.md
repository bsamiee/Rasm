# [NO_UNBOUNDED_FIELD_SIZING]

`taraz/no-unbounded-field-sizing` reports `field-sizing: content` on a field with no size limit, which grows with every character typed. Reference: [field-sizing](https://developer.mozilla.org/en-US/docs/Web/CSS/field-sizing).

## [01]-[REPORTS]

Any rule of the same element can hold the limit, a size or a maximum size on either axis. Keywords such as `auto` and `max-content` limit nothing. A `select` stays unreported, as its options bound it.

## [02]-[EXAMPLES]

Rejected:

```css
textarea { field-sizing: content; }
```

Accepted:

```css
textarea { field-sizing: content; max-inline-size: 40ch; }
```
