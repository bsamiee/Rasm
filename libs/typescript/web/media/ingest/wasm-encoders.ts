import { Duration, Effect, Exit, Layer, Predicate, UndefinedOr } from 'effect';
import { WebMediaError } from '#/errors';
import { DecodedImage } from '#/ingest/decoded-image';

// --- [TYPES] ---------------------------------------------------------------------------

type Encode = Effect.Success<NonNullable<(typeof DecodedImage.Encoders.Service)['image/jxl']>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const open = <Codec extends { readonly init: () => Promise<unknown> }>(mime: keyof typeof DecodedImage.Encoders.Service, load: () => Promise<Codec>, encodeWith: (codec: Codec) => Encode) => {
    const unavailable = WebMediaError.from({ _tag: 'Unavailable' }, mime);
    return Effect.tryPromise({ try: load, catch: unavailable }).pipe(
        Effect.tap(({ init }) => Effect.tryPromise({ try: () => init(), catch: unavailable })),
        Effect.map(encodeWith),
        Effect.cachedWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
    );
};

const percent = (quality: Parameters<Encode>[1]['quality']) => Predicate.isNumber(quality) && { quality: quality * 100 };

// --- [COMPOSITION] ---------------------------------------------------------------------

const WasmEncoders = {
    layer: Layer.effect(
        DecodedImage.Encoders,
        Effect.all({
            'image/jxl': open(
                'image/jxl',
                () => import('@jsquash/jxl/encode.js'),
                ({ default: encode }) =>
                    (pixels, { quality, effort, progressive = false }) =>
                        encode(pixels, { ...percent(quality), lossless: quality === 'lossless', progressive, ...UndefinedOr.map(effort, (share) => ({ effort: Math.round(1 + 8 * share) })) }),
            ),
            'image/avif': open(
                'image/avif',
                () => import('@jsquash/avif/encode.js'),
                ({ default: encode }) =>
                    (pixels, { quality, effort }) =>
                        encode(pixels, { ...percent(quality), lossless: quality === 'lossless', ...UndefinedOr.map(effort, (share) => ({ speed: Math.round(10 * (1 - share)) })) }),
            ),
            'image/webp': open(
                'image/webp',
                () => import('@jsquash/webp/encode.js'),
                ({ default: encode }) =>
                    (pixels, { quality, effort }) =>
                        encode(pixels, { ...percent(quality), lossless: quality === 'lossless' ? 1 : 0, ...UndefinedOr.map(effort, (share) => ({ method: Math.round(6 * share) })) }),
            ),
        }),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { WasmEncoders };
