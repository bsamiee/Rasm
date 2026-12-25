import { Effect } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readFile = () =>
    HttpClient.get(new URL('@6over3/zeroperl-ts/zeroperl.wasm', import.meta.url)).pipe(
        Effect.flatMap(HttpClientResponse.filterStatusOk),
        Effect.flatMap((response) => response.arrayBuffer),
        Effect.map((buffer) => ({ buffer })),
        Effect.provide(FetchHttpClient.layer),
        Effect.runPromise,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { readFile };
