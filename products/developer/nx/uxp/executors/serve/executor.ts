import { once } from 'node:events';
import process from 'node:process';
import { executor } from '@rasm/nx/executor';
import { serve } from '@rasm/uxp/serve';
import { Effect, Schema } from 'effect';
import { Manifest } from '#/manifest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const serveUxp = executor(
    Schema.Struct({}).annotate({
        description: 'Serves an unpacked Adobe UXP plugin build to running Adobe hosts through UXP Developer Tools, reloading on manifest updates and unloading at exit',
    }),
    function* (_options, context) {
        yield* Effect.raceAllFirst([Effect.forEach(yield* Manifest.locate(context), ({ folder }) => serve(folder), { concurrency: 'unbounded', discard: true }), ...['SIGINT', 'SIGTERM'].map((signalName) => Effect.promise((signal) => once(process, signalName, { signal })))]);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serveUxp };
