import { Duration, Effect, Exit, Layer, Record } from 'effect';
import { MediaError } from '#/errors';
import { Encoder } from '#/ingest/encoder';

// --- [COMPOSITION] ---------------------------------------------------------------------

const wasmEncoders = Layer.effect(
    Encoder,
    Effect.all(
        Record.map(
            { 'image/jxl': () => import('@jsquash/jxl/encode.js'), 'image/avif': () => import('@jsquash/avif/encode.js'), 'image/webp': () => import('@jsquash/webp/encode.js') },
            (load: () => Promise<{ readonly init: () => Promise<unknown>; readonly default: (pixels: ImageData, options: { readonly quality?: number }) => Promise<ArrayBuffer> }>, mime) =>
                Effect.tryPromise({ try: load, catch: MediaError.from({ _tag: 'Unavailable' }, mime) }).pipe(
                    Effect.tap((codec) => Effect.tryPromise({ try: () => codec.init(), catch: MediaError.from({ _tag: 'Unavailable' }, mime) })),
                    Effect.map(
                        (codec) =>
                            (pixels: ImageData, { quality }: Pick<ImageEncodeOptions, 'quality'>) =>
                                codec.default(pixels, quality === undefined ? {} : { quality: quality * 100 }),
                    ),
                    Effect.cachedWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
                ),
        ),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { wasmEncoders };
