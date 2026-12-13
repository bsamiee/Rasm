# [REQUIRE_ELLIPSIS_CONTRACT]

`taraz/require-ellipsis-contract` reports `text-overflow: ellipsis` without a non-visible overflow policy on the styled element. [Text overflow](https://drafts.csswg.org/css-overflow-3/#text-overflow)

## [01]-[REPORTS]

Wrapping text can still overflow when a word is too long. Both clipped and scrollable overflow support ellipsis.

## [02]-[EXAMPLES]

Rejected:

```css
.title { text-overflow: ellipsis; }
```

Accepted:

```css
.title { overflow-inline: clip; text-overflow: ellipsis; }
```
