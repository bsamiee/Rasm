# [NO_NEGATED_GROUP]

`taraz/no-negated-group` reports `!` over a group whose parts read with fewer negations on their own.

## [01]-[REASON]

Readers of `!(!ready || blocked)` undo one negation inside another. Its parts say `ready && !blocked`. Counting `!`, `!=`, and `!==` reports a group only where the other form has fewer negations. `!(a && b)` passes.

Comparisons by order keep their `!`; `!(a < b)` differs from `a >= b` for `NaN`. Where a value is read directly, `!ready` turns into `!!ready` to keep the result boolean.

## [02]-[REFUSED]

```ts
const next = !(!ready || blocked) ? start : wait;
```

## [03]-[ACCEPTED]

```ts
const next = ready && !blocked ? start : wait;
```

## [04]-[FIX]

`oxlint --fix` negates each part and swaps `&&` with `||`. Nested groups keep their `!` when distributing it does not reduce negations.
