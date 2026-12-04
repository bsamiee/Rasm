import { join } from 'node:path';
import { executor } from '@rasm/nx/runtime';
import { Effect, Schema } from 'effect';
import { FetchHttpClient } from 'effect/http';
import { find } from '#/host-packages';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Prints each change in place of making it, default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
        outputsOf: Schema.String.annotate({ description: 'Target whose dependency outputs on disk the run reads in place of its own, so a preview runs no build' }).pipe(Schema.optionalKey),
    }).annotate({
        description: 'Brings the store item of each packed host package to what its project and the builds it depends on state',
    }),
    function* ({ dryRun, outputsOf }, context) {
        const files = yield* Effect.cached(outputsOf === undefined ? context.files : context.outputs(outputsOf));
        const [written, deployed] = yield* Effect.all([files, find({ ...context, files }, ({ host, packed }) => (packed ? host.deploy : undefined))]);
        yield* Effect.forEach(deployed, ([found, { run }]) => run(found, { files: written.map((file) => join(context.root, file)), dryRun }), { discard: true }).pipe(Effect.provide(FetchHttpClient.layer));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
