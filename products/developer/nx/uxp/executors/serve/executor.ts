import { once } from 'node:events';
import process from 'node:process';
import { executor } from '@rasm/nx/executor';
import { Effect, Schema } from 'effect';
import { locateManifests } from '#/locate-manifests';

// --- [COMPOSITION] ---------------------------------------------------------------------

const serve = executor(
    Schema.Struct({}).annotate({
        description: 'Serves an unpacked Adobe UXP plugin build to running Adobe hosts through UXP Developer Tools, reloading on manifest updates and unloading at exit',
    }),
    function* (_options, context) {
        const uxp = yield* Effect.promise(() => import('@rasm/uxp/serve.node'));
        yield* Effect.raceAllFirst([Effect.forEach(yield* locateManifests(context), ({ folder }) => uxp.serve(folder), { concurrency: 'unbounded', discard: true }), ...['SIGINT', 'SIGTERM'].map((signalName) => Effect.promise((signal) => once(process, signalName, { signal })))]);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
