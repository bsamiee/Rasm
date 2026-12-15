import { dirname, join } from 'node:path';
import { Effect, FileSystem, Layer, Record } from 'effect';
import { Digest } from 'effect/crypto';
import { Icon } from '#/icon';
import { IconComposer } from '#/platforms/apple';
import { ResvgRenderer } from '#/rendition/renderer.node';

// --- [COMPOSITION] ---------------------------------------------------------------------

const AppleIcons = {
    write: Effect.fn('AppleIcons.write')(function* ({ iconsDir, stem, documents, extent, stroke }: { readonly iconsDir: string; readonly stem: string; readonly documents: readonly string[]; readonly extent: number; readonly stroke: number }) {
        const fs = yield* FileSystem.FileSystem;
        const files = Record.toEntries(
            yield* Icon.fromDirectory(iconsDir, stem).pipe(
                Effect.flatMap((icon) => IconComposer.build(icon, { extent, stroke })),
                Effect.flatMap((composed) => composed.files()),
                Effect.provide(Layer.merge(ResvgRenderer.layer, Digest.layerWebCrypto)),
            ),
        );
        yield* Effect.forEach(
            documents,
            (document) => fs.remove(document, { recursive: true, force: true }).pipe(Effect.andThen(Effect.forEach(files, ([name, bytes]) => fs.makeDirectory(dirname(join(document, name)), { recursive: true }).pipe(Effect.andThen(fs.writeFile(join(document, name), bytes))), { discard: true }))),
            { discard: true },
        );
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppleIcons };
