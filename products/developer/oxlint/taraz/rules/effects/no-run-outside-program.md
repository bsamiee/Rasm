# [NO_RUN_OUTSIDE_PROGRAM]

`taraz/no-run-outside-program` reports a program run where its module can be imported.

## [01]-[REASON]

`NodeRuntime.runMain` and other program runs start the program on import when placed inside an exported function or beside exports. Importing the file from a test or another module then runs the program. Place the run in the last statement of a module exporting nothing, or under `if (import.meta.main)`.

## [02]-[REFUSED]

```ts
import { NodeRuntime } from '@effect/platform-node';

export const start = () => NodeRuntime.runMain(program);
```

## [03]-[ACCEPTED]

```ts
import { NodeRuntime } from '@effect/platform-node';

export const program = main;
if (import.meta.main) {
    NodeRuntime.runMain(program);
}
```
