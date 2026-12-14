import { dirname, join, resolve } from 'node:path';
import { Effect, FileSystem, Layer, Record } from 'effect';
import { Digest } from 'effect/crypto';
import { Icon } from '#/icon';
import { IconComposer } from '#/platforms/apple';
import { ResvgRenderer } from '#/rendition/renderer.node';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULTS = { extent: 528, stroke: 0.09375, stem: 'mark' } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const AppleIcons = {
    defaults: DEFAULTS,
    write: Effect.fn('AppleIcons.write')(function* ({ iconsDir, documents, extent = DEFAULTS.extent, stroke = DEFAULTS.stroke, stem = DEFAULTS.stem }: { readonly iconsDir: string; readonly documents: readonly string[]; readonly extent?: number; readonly stroke?: number; readonly stem?: string }) {
        const fs = yield* FileSystem.FileSystem;
        const files = Record.toEntries(
            yield* Icon.fromDirectory(iconsDir, stem).pipe(
                Effect.flatMap((icon) => IconComposer.build(icon, { extent, stroke })),
                Effect.flatMap((composed) => composed.files()),
                Effect.provide(Layer.merge(ResvgRenderer.layer, Digest.layerWebCrypto)),
            ),
        );
        yield* Effect.forEach(
            documents.map((document) => resolve(document)),
            (document) => fs.remove(document, { recursive: true, force: true }).pipe(Effect.andThen(Effect.forEach(files, ([name, bytes]) => fs.makeDirectory(dirname(join(document, name)), { recursive: true }).pipe(Effect.andThen(fs.writeFile(join(document, name), bytes))), { discard: true }))),
            { discard: true },
        );
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppleIcons };
