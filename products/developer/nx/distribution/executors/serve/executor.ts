import { once } from 'node:events';
import { executor } from '@rasm/nx/runtime';
import { serve } from '@rasm/uxp/serve';
import { Effect, Schema } from 'effect';
import { find } from '#/host-packages';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        answerTimeout: Schema.DurationFromString.pipe(Schema.annotateEncoded({ description: 'Longest wait for a host to answer a request, as a number and a unit', default: '5 seconds' })),
        reloadDebounce: Schema.DurationFromString.pipe(Schema.annotateEncoded({ description: 'Quiet time after the last write before hosts reload the build, as a number and a unit', default: '1 second' })),
    }).annotate({ description: 'Serves the build to running hosts until the run ends' }),
    function* (options, context) {
        const served = yield* find(context, ({ host, packed }) => (packed ? undefined : host.serve));
        yield* Effect.raceAllFirst([Effect.forEach(served, ([{ at }]) => serve(at, options), { concurrency: 'unbounded', discard: true }), ...['SIGINT', 'SIGTERM'].map((name) => Effect.promise((signal) => once(process, name, { signal })))]);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
