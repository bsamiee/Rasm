# [NO_ASYNC_FUNCTION]

`taraz/no-async-function` reports async functions, apart from an async generator passed to a call the options name as taking a stream.

## [01]-[REASON]

Steps of an async function run outside Effect, so a rejection has no typed failure and interruption leaves them running. Return an Effect built with `Effect.gen`, and bridge each promise through `Effect.tryPromise`.

## [02]-[REFUSED]

```ts
const read = async (url: string) => (await fetch(url)).text();
```

## [03]-[ACCEPTED]

```ts
import { Effect } from 'effect';

const read = (url: string) => Effect.tryPromise((signal) => fetch(url, { signal }).then((response) => response.text()));
```

## [04]-[OPTIONS]

`streams` lists, for each function name, the first arguments whose handler can be an async generator. None are allowed by default:

```json
{ "rules": { "taraz/no-async-function": ["error", { "streams": { "on": ["turn.step"] } }] } }
```
