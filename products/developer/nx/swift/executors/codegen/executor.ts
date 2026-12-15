import { join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { Effect, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Weight = Schema.Finite.check(Schema.isGreaterThan(0));

// --- [COMPOSITION] ---------------------------------------------------------------------

const codegen = executor(
    Schema.Struct({
        documents: Schema.String.pipe(Schema.NonEmptyArray).annotate({ description: 'Icon Composer documents, each written from the master in the icons folder of the project' }),
        stem: executor.defaulted(Schema.NonEmptyString, 'mark', 'File stem of the master and its optical sizes in the icons folder'),
        extent: executor.defaulted(Weight, 528, 'Points of the 1024-point document the mark spans'),
        stroke: executor.defaulted(Weight, 3 / 32, 'Stroke width as a fraction of the master canvas width'),
    }).annotate({ description: 'Replaces each Icon Composer document with the one IconComposer builds from the master in the icons folder of the project' }),
    function* ({ documents, stem, extent, stroke }, { root, project }) {
        const { AppleIcons } = yield* Effect.promise(() => import('@rasm/iconography/platforms/apple.node'));
        yield* AppleIcons.write({ iconsDir: join(root, project.data.root, 'icons'), stem, documents: documents.map((document) => resolve(root, document)), extent, stroke });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { codegen };
