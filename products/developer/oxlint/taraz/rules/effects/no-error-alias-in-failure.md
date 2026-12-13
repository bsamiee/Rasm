# [NO_ERROR_ALIAS_IN_FAILURE]

`taraz/no-error-alias-in-failure` reports a local binding that carries a native `Error` into `Effect.fail`.

## [01]-[REASON]

Recoverable failures need a case callers can identify. The native Effect diagnostic handles direct construction. Taraz follows a local constant holding either the constructor or its result. It leaves host errors, defects, shadowed constructors and the cause of a tagged error alone.

## [02]-[REFUSED]

```ts
import { Effect } from 'effect';

const failure = new Error('missing');
Effect.fail(failure);
```

## [03]-[ACCEPTED]

```ts
import { Effect } from 'effect';

Effect.fail(MissingRecord.make({ id }));
Effect.die(defect);
```
