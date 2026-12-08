import { dirname, join, resolve } from 'node:path';
import { IconComposer } from '@rasm/iconography/platforms/apple.node';
import { Renderer } from '@rasm/iconography/rendition/renderer.node';
import { Icon } from '@rasm/iconography/source/icon';
import { executor } from '@rasm/nx/executor';
import { Effect, FileSystem, Layer, Record, Schema } from 'effect';
import { Digest } from 'effect/crypto';

// --- [MODELS] --------------------------------------------------------------------------

const Weight = Schema.Finite.check(Schema.isGreaterThan(0));

// --- [COMPOSITION] ---------------------------------------------------------------------

const codegenSwift = executor(
    Schema.Struct({
        documents: Schema.String.pipe(Schema.NonEmptyArray).annotate({ description: 'Icon Composer documents, each written from the mark master in the icons folder beside it' }),
        extent: Weight.annotate({ description: 'Points of the 1024-point document the mark spans', default: 528 }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(528))),
        stroke: Weight.annotate({ description: 'Stroke width as a fraction of the document', default: 0.09375 }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(0.09375))),
    }).annotate({ description: 'Replaces each Icon Composer document with the one IconComposer builds from its mark master' }),
    function* ({ documents, extent, stroke }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        yield* Effect.forEach(
            documents.map((document) => resolve(root, document)),
            Effect.fnUntraced(function* (document) {
                const icon = yield* Icon.fromDirectory(join(dirname(document), 'icons'), 'mark');
                const files = yield* (yield* IconComposer.build(icon, { extent, stroke })).files();
                yield* fs.remove(document, { recursive: true, force: true });
                yield* Effect.forEach(Record.toEntries(files), ([name, bytes]) => fs.makeDirectory(dirname(join(document, name)), { recursive: true }).pipe(Effect.andThen(fs.writeFile(join(document, name), bytes))), { discard: true });
            }),
            { discard: true },
        ).pipe(Effect.provide(Layer.merge(Renderer.layer, Digest.layerWebCrypto)));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { codegenSwift };
