# [NO_EVAL_WORKER]

`taraz/no-eval-worker` reports a worker built from source text.

## [01]-[REASON]

Worker source held in a string escapes type checking, linting, and bundling. This applies to Node's `eval` option, data URLs, and object URLs built from inline blob text. Pass the worker module as a URL so bundlers and checkers can read it. Blob URLs can still load a bundle fetched at runtime.

## [02]-[REFUSED]

```ts
import { Worker } from 'node:worker_threads';

new Worker(source, { eval: true });
```

## [03]-[ACCEPTED]

```ts
new Worker(new URL('./worker.ts', import.meta.url), { name: 'render' });
```
