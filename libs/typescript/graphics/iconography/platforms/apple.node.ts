import { Effect, Layer, type Schema } from 'effect';
import { Digest } from 'effect/crypto';
import { Icon } from '#/icon';
import { IconComposer } from '#/platforms/apple';
import { ResvgRenderer } from '#/rendition/renderer.node';

// --- [TYPES] ---------------------------------------------------------------------------

interface AppleIconsOptions extends Schema.Schema.Type<typeof IconComposer.Options> {
    readonly iconsDir: string;
    readonly stem: string;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const AppleIcons = {
    files: Effect.fn('AppleIcons.files')(
        function* ({ iconsDir, stem, ...options }: AppleIconsOptions) {
            const composed = yield* Effect.flatMap(Icon.fromDirectory(iconsDir, stem), (icon) => IconComposer.build(icon, options));
            return yield* composed.files();
        },
        Effect.provide(Layer.merge(ResvgRenderer.layer, Digest.layerWebCrypto)),
    ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppleIcons, type AppleIconsOptions };
