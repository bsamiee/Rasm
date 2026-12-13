# [NO_PACKED_BINDING]

`taraz/no-packed-binding` reports an array literal destructured only to bind its elements at once.

## [01]-[REASON]

The array exists for one statement and hides that each element is a separate value. When the pattern binds fewer elements than the array holds, the extra calls still run and their results vanish inside the destructuring.

## [02]-[REFUSED]

```ts
const [a, b] = [1, two()] as const;
const [name] = [reader.text(), reader.text()];
```

## [03]-[ACCEPTED]

```ts
const a = 1;
const b = two();
const name = reader.text();
reader.text();
```

## [04]-[FIX]

`oxlint --fix` writes one `const` per element of a packed array. An array dropping values gets no fix, as the dropped calls need a place chosen by hand.
