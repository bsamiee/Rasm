import { dirname, join, resolve } from 'node:path';
import { Icon } from '@rasm/iconography/icon';
import { IconComposer } from '@rasm/iconography/platforms/apple.node';
import { Renderer } from '@rasm/iconography/rendition/renderer.node';
import { executor } from '@rasm/nx/executor';
import { Effect, FileSystem, Layer, Record, Schema } from 'effect';
import { Digest } from 'effect/crypto';

// --- [MODELS] --------------------------------------------------------------------------

const Weight = Schema.Finite.check(Schema.isGreaterThan(0));

// --- [COMPOSITION] ---------------------------------------------------------------------

const codegenSwift = executor(
    Schema.Struct({
        documents: Schema.String.pipe(Schema.NonEmptyArray).annotate({ description: 'Icon Composer documents, each written from the mark master in the icons folder of the project' }),
        extent: Weight.annotate({ description: 'Points of the 1024-point document the mark spans', default: 528 }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(528))),
        stroke: Weight.annotate({ description: 'Stroke width as a fraction of the document', default: 0.09375 }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(0.09375))),
    }).annotate({ description: 'Replaces each Icon Composer document with the one IconComposer builds from the mark master of the project' }),
    function* ({ documents, extent, stroke }, { root, project }) {
        const fs = yield* FileSystem.FileSystem;
        const files = Record.toEntries(
            yield* Icon.fromDirectory(join(root, project.data.root, 'icons'), 'mark').pipe(
                Effect.flatMap((icon) => IconComposer.build(icon, { extent, stroke })),
                Effect.flatMap((composed) => composed.files()),
                Effect.provide(Layer.merge(Renderer.layer, Digest.layerWebCrypto)),
            ),
        );
        yield* Effect.forEach(
            documents.map((document) => resolve(root, document)),
            (document) => fs.remove(document, { recursive: true, force: true }).pipe(Effect.andThen(Effect.forEach(files, ([name, bytes]) => fs.makeDirectory(dirname(join(document, name)), { recursive: true }).pipe(Effect.andThen(fs.writeFile(join(document, name), bytes))), { discard: true }))),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { codegenSwift };
