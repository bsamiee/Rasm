# [NO_IGNORED_EXIT_CODE]

`taraz/no-ignored-exit-code` reports process output read without its exit code.

## [01]-[REASON]

`string`, `lines`, `streamString`, and `streamLines` of `ChildProcessSpawner` return the output of a process that failed as if it succeeded. Spawning the command and reading `exitCode` beside its output keeps the failure.

## [02]-[REFUSED]

```ts
import { ChildProcessSpawner } from 'effect/process';

function* read() {
    const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
    return yield* spawner.string(command);
}
```

## [03]-[ACCEPTED]

```ts
import { ChildProcessSpawner } from 'effect/process';

function* read() {
    const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
    return yield* spawner.exitCode(command);
}
```
