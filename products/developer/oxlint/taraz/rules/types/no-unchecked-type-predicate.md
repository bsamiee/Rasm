# [NO_UNCHECKED_TYPE_PREDICATE]

`taraz/no-unchecked-type-predicate` reports a type predicate over a type parameter the caller chooses and no argument checks.

## [01]-[REASON]

`<A>(value: unknown): value is A` promises a caller-selected type. A generic constraint limits the possible types while still allowing a caller to select a narrower one. Derive the narrowed type from a decoder, discriminant, or guard the body uses.

## [02]-[REFUSED]

```ts
const is = <A>(value: unknown): value is A => value !== null;
```

## [03]-[ACCEPTED]

```ts
const is = <K extends keyof Table>(key: K, value: unknown): value is Table[K] => test(key, value);
```
