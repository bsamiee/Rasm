# [NO_EMPTY_OBJECT_SPREAD]

`taraz/no-empty-object-spread` omits optional properties without building an empty fallback.

## [01]-[REASON]

Spreading a falsy value into an object adds no keys. Keep the original test for absence so that zero, false and the empty string survive. Assigning `undefined` creates a key that consumers can still observe.

## [02]-[REFUSED]

```ts
const options = { ...(limit === undefined ? {} : { limit }) };
```

## [03]-[ACCEPTED]

```ts
const options = { ...(limit !== undefined && { limit }) };
```

## [04]-[FIX]

`oxlint --fix` writes `test && fields` when the test is a boolean expression, and flips an equality when the empty object comes first.
