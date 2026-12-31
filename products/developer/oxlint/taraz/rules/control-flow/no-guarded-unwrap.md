# [NO_GUARDED_UNWRAP]

`taraz/no-guarded-unwrap` reports a ternary that tests a variant guard and reads the narrowed field by hand in an arm.

## [01]-[REASON]

Guard tests followed by field reads repeat the variant check that `match` performs. `match` passes each arm its narrowed field. Checks cover both branches of `Result` and `Exit`, including negated or reversed guards. Branches that read the whole narrowed object keep their guard.

For an `Option` or successful `Result` with a nullish fallback, `getOrUndefined` and `getOrNull` read the value directly.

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

## [04]-[FIX]

`oxlint --fix` writes the `match`, `getOrUndefined`, or `getOrNull` call when each arm reads the subject through its narrowed field alone.
