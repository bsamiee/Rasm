# [NO_PIPED_UNINTERRUPTIBLE_FORK]

`taraz/no-piped-uninterruptible-fork` reports a fork made uninterruptible after it starts.

## [01]-[REASON]

`Effect.forkChild(Effect.uninterruptible(run))` starts the fiber interruptible, so an interruption that arrives before the first step runs stops it. The fork option `{ uninterruptible: true }` makes the fiber uninterruptible from its start.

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
Effect.forkDetach(run, { uninterruptible: true });
```
