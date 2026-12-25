# [NO_NEGATED_GROUP]

`taraz/no-negated-group` reports `!` over a group whose parts read with fewer negations on their own.

## [01]-[REASON]

A reader of `!(!ready || blocked)` undoes one negation inside another. Its parts say `ready && !blocked`. The rule counts each `!`, `!=` and `!==`, and reports a group only where the other form has fewer, so `!(a && b)` passes.

Comparisons by order keep their `!`, as `!(a < b)` differs from `a >= b` for `NaN`. Where a value is read as it is, `!ready` turns into `!!ready`, so the result stays a boolean.

## [02]-[REFUSED]

```ts
const next = !(!ready || blocked) ? start : wait;
```

## [03]-[ACCEPTED]

```ts
const next = ready && !blocked ? start : wait;
```

## [04]-[FIX]

`oxlint --fix` negates each part and swaps `&&` with `||`. A nested group keeps its `!` where that takes fewer.
