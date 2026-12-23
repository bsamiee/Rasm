import { dirname, join } from 'node:path';
import { Effect, FileSystem, Layer, Record, type Schema } from 'effect';
import { Digest } from 'effect/crypto';
import { Icon } from '#/icon';
import { IconComposer } from '#/platforms/apple';
import { ResvgRenderer } from '#/rendition/renderer.node';

// --- [TYPES] ---------------------------------------------------------------------------

interface AppleIconsOptions extends Schema.Schema.Type<typeof IconComposer.Options> {
    readonly iconsDir: string;
    readonly stem: string;
    readonly documents: readonly string[];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const AppleIcons = {
    write: Effect.fn('AppleIcons.write')(function* ({ iconsDir, stem, documents, ...options }: AppleIconsOptions) {
        const fs = yield* FileSystem.FileSystem;
        const files = Record.toEntries(
            yield* Icon.fromDirectory(iconsDir, stem).pipe(
                Effect.flatMap((icon) => IconComposer.build(icon, options)),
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

export { AppleIcons, type AppleIconsOptions };
