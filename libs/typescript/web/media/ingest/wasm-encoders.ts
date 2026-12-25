import type { EncodeOptions } from '@jsquash/avif/meta.js';
import { Duration, Effect, Exit, Layer, Number, Predicate } from 'effect';
import { WebMediaError } from '#/errors';
import { DecodedImage } from '#/ingest/decoded-image';

// --- [TYPES] ---------------------------------------------------------------------------

type Encoding = Parameters<Effect.Success<NonNullable<typeof DecodedImage.Encoders.Service[keyof typeof DecodedImage.Encoders.Service]>>>[1];

// --- [OPERATIONS] ----------------------------------------------------------------------

const encoder = Effect.fnUntraced(
    function* <Options>(mime: keyof typeof DecodedImage.Encoders.Service, load: () => Promise<{ readonly init: () => Promise<unknown>; readonly default: (pixels: ImageData, options: Options) => Promise<ArrayBuffer> }>, tune: (encoding: Encoding) => Options) {
        const unavailable = WebMediaError.from({ _tag: 'Unavailable' }, mime);
        const { init, default: encode } = yield* Effect.tryPromise({ try: load, catch: unavailable });
        yield* Effect.tryPromise({ try: () => init(), catch: unavailable });
        return (pixels: ImageData, encoding: Encoding) => encode(pixels, tune(encoding));
    },
    Effect.cachedWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
);

const percent = (quality: Encoding['quality']) => Predicate.isNumber(quality) && { quality: quality * 100 };

const steps = (effort: number, { minimum, maximum }: { readonly minimum: number; readonly maximum: number }) => Number.round(minimum + effort * (maximum - minimum), 0);

// --- [COMPOSITION] ---------------------------------------------------------------------

const wasmEncoders = Layer.effect(
    DecodedImage.Encoders,
    Effect.all({
        'image/jxl': encoder(
            'image/jxl',
            () => import('@jsquash/jxl/encode.js'),
            ({ quality, effort, progressive = false }) => ({ ...percent(quality), lossless: quality === 'lossless', progressive, ...(effort !== undefined && { effort: steps(effort, { minimum: 1, maximum: 9 }) }) }),
        ),
        'image/avif': encoder<Partial<EncodeOptions>>(
            'image/avif',
            () => import('@jsquash/avif/encode.js'),
            ({ quality, effort }) => ({ ...percent(quality), lossless: quality === 'lossless', ...(effort !== undefined && { speed: steps(effort, { minimum: 10, maximum: 0 }) }) }),
        ),
        'image/webp': encoder(
            'image/webp',
            () => import('@jsquash/webp/encode.js'),
            ({ quality, effort }) => ({ ...percent(quality), lossless: quality === 'lossless' ? 1 : 0, ...(effort !== undefined && { method: steps(effort, { minimum: 0, maximum: 6 }) }) }),
        ),
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { wasmEncoders };
