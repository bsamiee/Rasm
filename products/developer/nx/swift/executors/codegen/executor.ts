import { resolve } from 'node:path';
import { IconComposer } from '@rasm/iconography/platforms/apple';
import { executor } from '@rasm/nx/executor';
import { Effect, Schema } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const codegen = executor(
    Schema.Struct({
        documents: Schema.String.pipe(Schema.NonEmptyArray).annotate({ description: 'Icon Composer documents, each written from the master in the masters folder' }),
        masters: Schema.NonEmptyString.annotate({ description: 'Folder holding the master and its optical sizes, relative to the workspace root' }),
        stem: executor.defaulted(Schema.NonEmptyString, 'mark', 'File stem of the master and its optical sizes in the masters folder'),
        extent: executor.defaulted(IconComposer.Options.fields.extent, 528, 'Points of the 1024-point document the mark spans'),
        stroke: executor.defaulted(IconComposer.Options.fields.stroke, 3 / 32, 'Stroke width as a fraction of the master canvas width'),
        theme: IconComposer.Options.fields.theme.annotate({ description: 'Theme, or light and dark schemes, toning each layer of the mark by role and part' }),
        background: IconComposer.Options.fields.background.annotate({ description: 'Document fill color, or light and dark fill colors' }),
    }).annotate({ description: 'Replaces each Icon Composer document with the one IconComposer builds from the master in the masters folder' }),
    function* ({ documents, masters, stem, ...options }, { root }) {
        return yield* Effect.promise(() => import('@rasm/iconography/platforms/apple.node')).pipe(Effect.flatMap(({ AppleIcons }) => AppleIcons.write({ iconsDir: resolve(root, masters), stem, documents: documents.map((document) => resolve(root, document)), ...options })));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { codegen };
