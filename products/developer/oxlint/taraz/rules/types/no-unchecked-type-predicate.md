# [NO_UNCHECKED_TYPE_PREDICATE]

`taraz/no-unchecked-type-predicate` reports a type predicate over a type parameter the caller chooses and no argument checks.

## [01]-[REASON]

`<A>(value: unknown): value is A` lets every caller narrow to any type while the body tests nothing about `A`, so the predicate is an unchecked cast. The narrowed type derives from an argument the body tests.

## [02]-[REFUSED]

```ts
const is = <A>(value: unknown): value is A => value !== null;
```

## [03]-[ACCEPTED]

```ts
const is = <K extends keyof Table>(key: K, value: unknown): value is Table[K] => test(key, value);
```
