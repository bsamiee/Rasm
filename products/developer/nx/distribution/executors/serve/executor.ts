import { once } from 'node:events';
import { executor } from '@rasm/nx/runtime';
import { serve } from '@rasm/uxp/serve';
import { Effect, Schema } from 'effect';
import { find } from '#/host-packages';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        answerTimeout: Schema.DurationFromString.pipe(Schema.annotateEncoded({ description: "Longest wait for a host's answer to each request the development server sends it, as a number and a unit", default: '5 seconds' })),
        reloadDebounce: Schema.DurationFromString.pipe(Schema.annotateEncoded({ description: "Quiet time after the build's last write before the development server reloads it in each host, as a number and a unit", default: '1 second' })),
    }).annotate({
        title: 'Serve',
        description: "Serves what the project's build wrote to the running hosts that load it, through the development server its host row names, until the run ends",
    }),
    function* (options, context) {
        const served = yield* find(context, ({ host, packed }) => (packed ? undefined : host.serve));
        yield* Effect.raceAllFirst([Effect.forEach(served, ([{ at }]) => serve(at, options), { concurrency: 'unbounded', discard: true }), ...['SIGINT', 'SIGTERM'].map((name) => Effect.promise((signal) => once(process, name, { signal })))]);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
