import { Effect, type Scope } from 'effect';
import { MediaError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type Encoding = ImageEncodeOptions & { readonly width: number; readonly subject: string };

// --- [OPERATIONS] ----------------------------------------------------------------------

const bitmap = (source: ImageBitmapSource, subject: string, options?: ImageBitmapOptions): Effect.Effect<ImageBitmap, MediaError, Scope.Scope> =>
    Effect.acquireRelease(Effect.tryPromise({ try: () => createImageBitmap(source, options), catch: MediaError.of('Unreadable', subject) }), (opened) => Effect.sync(() => opened.close()));

const Rendition = Object.assign(
    Effect.fn('Rendition')(function* (source: ImageBitmapSource, { width, subject, ...encoding }: Encoding) {
        const unsupported = MediaError.of('Unsupported', subject);
        const resized = yield* bitmap(source, subject, { resizeWidth: width, resizeQuality: 'high' });
        const canvas = new OffscreenCanvas(resized.width, resized.height);
        const context = yield* Effect.mapError(Effect.fromNullishOr(canvas.getContext('bitmaprenderer')), unsupported);
        context.transferFromImageBitmap(resized);
        return yield* Effect.tryPromise({ try: () => canvas.convertToBlob(encoding), catch: unsupported });
    }, Effect.scoped),
    { bitmap },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rendition };
