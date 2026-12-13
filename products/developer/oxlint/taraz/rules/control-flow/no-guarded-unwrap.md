# [NO_GUARDED_UNWRAP]

`taraz/no-guarded-unwrap` reports a ternary that tests a variant guard and reads the narrowed field by hand in an arm.

## [01]-[REASON]

A guard and a field read split one case analysis into 2 steps that can drift apart, and the field name repeats what the variant already states. `match` of the variant's module folds both arms and hands each its payload.

For an `Option` or successful `Result` with a nullish fallback, `getOrUndefined` and `getOrNull` read the payload directly.

## [02]-[REFUSED]

```ts
import { Option } from 'effect';

const label = Option.isSome(found) ? found.value.name : 'none';
```

## [03]-[ACCEPTED]

```ts
import { Option } from 'effect';

const label = Option.match(found, { onNone: () => 'none', onSome: ({ name }) => name });
```
