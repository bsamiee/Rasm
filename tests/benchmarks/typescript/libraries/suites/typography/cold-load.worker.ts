import { parentPort, workerData } from 'node:worker_threads';
import { Clock, Duration, Effect, Option, Schema } from 'effect';
import { Wasm } from '#/suites/typography/wasm';

// --- [COMPOSITION] ---------------------------------------------------------------------

const runtime = Schema.decodeUnknownSync(Wasm.Runtime)(workerData);
await Effect.runPromise(
    Effect.gen(function* () {
        const started = yield* Clock.monotonicTimeNanos;
        const proof = yield* Wasm.probe(runtime);
        const elapsed = Duration.nanos((yield* Clock.monotonicTimeNanos) - started);
        Option.getOrThrow(Option.fromNullishOr(parentPort)).postMessage({ overriddenDuration: Duration.toMillis(elapsed), proof });
    }),
);
