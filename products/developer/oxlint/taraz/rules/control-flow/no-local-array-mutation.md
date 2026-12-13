# [NO_LOCAL_ARRAY_MUTATION]

`taraz/no-local-array-mutation` reports in-place mutation of an array the function built itself.

## [01]-[REASON]

`push`, `pop`, `shift`, `unshift`, `splice`, `sort`, `reverse`, `fill`, and `copyWithin` change an array after it is bound, so each read depends on the statements before it. A local array comes whole from `Array` transforms, `toSorted`, `toReversed`, `toSpliced`, or a fold. Arrays received as parameters, held by other objects, or built by other constructors stay out of scope.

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
