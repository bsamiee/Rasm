# [NO_LOCAL_ARRAY_MUTATION]

`taraz/no-local-array-mutation` reports in-place mutation of a locally built array.

## [01]-[REASON]

Mutator calls, index assignments, and writes to `length` make a local array depend on earlier statements. Build its contents with a traversal, collection builder, or copying array operation. Tracking follows literal array seeds through reductions that return their accumulator. Effect's `Array.fromIterable` can return the supplied array by reference; its output is local only if the input is local or the conversion creates a fresh array.

## [02]-[REFUSED]

```ts
const xs: number[] = [];
xs.push(1);
const ys = [...src];
ys.sort();
```

## [03]-[ACCEPTED]

```ts
import { Array } from 'effect';

const xs = [1];
const ys = Array.sort(src, order);
const zs = src.toReversed();
```

## [04]-[OPTIONS]

`directives` lists directives opening functions a compiler translates into another language where arrays are writable storage, `['use gpu']` by default:

```json
{ "rules": { "taraz/no-local-array-mutation": ["error", { "directives": ["use gpu"] }] } }
```
