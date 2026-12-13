# [NO_JOINED_KEY]

`taraz/no-joined-key` reports a compound key built by joining its parts into one string.

## [01]-[REASON]

A joined string key collides once a part contains the separator, and readers must split it again to recover the parts. `HashMap` and `HashSet` key by structural equality on the parts, and a nested `Map` keys by each part in turn.

## [02]-[REFUSED]

```ts
const key = `${a}\0${b}`;
const other = [a, b].join('\0');
```

## [03]-[ACCEPTED]

```ts
const table = new Map([[a, new Map([[b, value]])]]);
const found = table.get(a)?.get(b);
```
