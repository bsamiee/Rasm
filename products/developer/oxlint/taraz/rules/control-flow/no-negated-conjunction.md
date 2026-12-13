# [NO_NEGATED_CONJUNCTION]

`taraz/no-negated-conjunction` distributes `!` over `&&`.

## [01]-[REASON]

Evaluation stops at the first falsy operand. Inverting equality preserves that behavior. Ordered comparisons keep their negation because both `x < y` and `x >= y` can be false when either value is `NaN`.

## [02]-[REFUSED]

```ts
const reject = !(ready && count >= limit && status === expected);
```

## [03]-[ACCEPTED]

```ts
const reject = !ready || !(count >= limit) || status !== expected;
```
