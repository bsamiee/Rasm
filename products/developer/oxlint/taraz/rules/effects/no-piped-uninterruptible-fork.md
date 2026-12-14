# [NO_PIPED_UNINTERRUPTIBLE_FORK]

`taraz/no-piped-uninterruptible-fork` reports a fork made uninterruptible after it starts.

## [01]-[REASON]

`Effect.forkChild(Effect.uninterruptible(run))` schedules an interruptible fiber. An interruption can stop it before its first step. The option `{ uninterruptible: true }` protects the fiber from creation. `{ startImmediately: true }` runs the first step before returning from the fork.

## [02]-[REFUSED]

```ts
import { Effect } from 'effect';

Effect.forkChild(Effect.uninterruptible(run));
run.pipe(Effect.uninterruptible, Effect.forkDetach);
```

## [03]-[ACCEPTED]

```ts
import { Effect } from 'effect';

Effect.forkChild(run, { uninterruptible: true });
Effect.forkDetach(Effect.uninterruptible(run), { startImmediately: true });
```

## [04]-[FIX]

Editors suggest the `uninterruptible` option on forks without other options. It covers the whole fiber from its first step.
