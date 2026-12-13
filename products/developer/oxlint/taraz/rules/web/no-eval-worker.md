# [NO_EVAL_WORKER]

`taraz/no-eval-worker` reports a worker built from source text.

## [01]-[REASON]

Worker source held in a string escapes type checking, linting, and bundling, and runs through `eval`. The worker module passes as a URL, which bundlers resolve and checkers read.

## [02]-[REFUSED]

```ts
new Worker(source, { eval: true });
```

## [03]-[ACCEPTED]

```ts
new Worker(new URL('./worker.ts', import.meta.url), { name: 'render' });
```
