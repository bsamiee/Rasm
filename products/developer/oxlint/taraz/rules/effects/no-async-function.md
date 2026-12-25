# [NO_ASYNC_FUNCTION]

`taraz/no-async-function` reports async functions, and async generators that only yield.

## [01]-[REASON]

Steps of an async function run outside Effect, so a rejection has no typed failure and interruption leaves them running. Return an Effect built with `Effect.gen`, and bridge each promise through `Effect.tryPromise`. Elements of an async generator belong in a `Stream`.

A generator that returns a value stays unreported. A `Stream` ends with no value, so a host that reads both the elements and the result can take no other form.

## [02]-[REFUSED]

```ts
const read = async (url: string) => (await fetch(url)).text();
const pages = async function* (first: Page) { yield* first.rows; };
```

## [03]-[ACCEPTED]

```ts
import { Effect } from 'effect';

const read = (url: string) => Effect.tryPromise((signal) => fetch(url, { signal }).then((response) => response.text()));

on('turn.step', async function* (event, next) { return yield* next(event); });
```
