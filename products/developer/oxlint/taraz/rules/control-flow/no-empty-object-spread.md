# [NO_EMPTY_OBJECT_SPREAD]

`taraz/no-empty-object-spread` reports a conditional object spread whose fallback branch is an empty object literal.

## [01]-[REASON]

Spreading a falsy value into an object adds no keys. Keep the original test for absence to preserve zero, false, and the empty string. Assigning `undefined` creates an observable key.

## [02]-[REFUSED]

```ts
const options = { ...(limit === undefined ? {} : { limit }) };
```

## [03]-[ACCEPTED]

```ts
const options = { ...(limit !== undefined && { limit }) };
```

## [04]-[FIX]

`oxlint --fix` writes `test && fields` when the test is a boolean expression and negates the test when the empty object comes first.
