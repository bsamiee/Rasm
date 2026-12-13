# [NO_JOINED_KEY]

`taraz/no-joined-key` reports a compound key built by joining its parts into one string.

## [01]-[REASON]

Joining key parts can hide a separator that occurs inside a part. `HashMap` and `HashSet` compare parts structurally, and nested maps preserve native key identity. Delimited text passed to a protocol has its own grammar.

## [02]-[REFUSED]

```ts
const table = new Map();
table.get(`${a}\0${b}`);
table.set([a, b].join(':'), value);
```

## [03]-[ACCEPTED]

```ts
const table = new Map([[a, new Map([[b, value]])]]);
const found = table.get(a)?.get(b);
```
