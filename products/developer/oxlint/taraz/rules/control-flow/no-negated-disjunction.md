# [NO_NEGATED_DISJUNCTION]

`taraz/no-negated-disjunction` distributes `!` over `||`.

## [01]-[REASON]

Evaluation stops at the first truthy operand. In a condition, negating `!ready` can recover `ready` directly. Callers that use the result as a value still need a Boolean.

By default, `!(a && b || c)` passes. Set `enforceForMixedOperators` to `true` to also check expressions that mix `&&` and `||` without parentheses.

## [02]-[REFUSED]

```ts
const proceed = !(!ready || blocked) ? start : wait;
```

## [03]-[ACCEPTED]

```ts
const proceed = ready && !blocked ? start : wait;
```
