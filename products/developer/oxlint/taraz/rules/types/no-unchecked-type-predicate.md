# [NO_UNCHECKED_TYPE_PREDICATE]

`taraz/no-unchecked-type-predicate` reports a type predicate over a type parameter the caller chooses and no argument checks.

## [01]-[REASON]

`<A>(value: unknown): value is A` promises a caller-selected type. A generic constraint alone leaves the caller free to select a narrower type. Derive the narrowed type from a decoder, discriminant, or guard the body uses. A discarded witness, an array's length, or a union erased to `unknown` provides no runtime evidence about `A`.

## [02]-[REFUSED]

```ts
const is = <A>(value: unknown): value is A => value !== null;
```

## [03]-[ACCEPTED]

```ts
const is = <K extends keyof Table>(key: K, value: unknown): value is Table[K] => test(key, value);
```
