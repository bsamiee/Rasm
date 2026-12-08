import { ByteSize, Context, Effect, Option, type Record, type Scope } from 'effect';
import { MediaError } from '#/errors';
import { Rendition } from '#/rendition';

// --- [SERVICES] ------------------------------------------------------------------------

class Encoder extends Context.Service<Encoder, Partial<Record.ReadonlyRecord<typeof Rendition.Format.Type, Effect.Effect<(pixels: ImageData, options: Pick<ImageEncodeOptions, 'quality'>) => Promise<ArrayBuffer>, MediaError>>>>()('@rasm/web-media/ingest/encoder/Encoder') {
    static readonly decode = (source: ImageBitmapSource, subject: string, options?: ImageBitmapOptions): Effect.Effect<ImageBitmap, MediaError, Scope.Scope> =>
        Effect.acquireRelease(Effect.tryPromise({ try: () => createImageBitmap(source, options), catch: MediaError.of({ _tag: 'Unreadable' }, subject) }), (opened) => Effect.sync(() => opened.close()));
    static readonly formats: Effect.Effect<ReadonlySet<typeof Rendition.Format.Type>> = Effect.filter(
        Rendition.Format.literals,
        (mime) => {
            const canvas = new OffscreenCanvas(1, 1);
            return Effect.fromNullishOr(canvas.getContext('2d')).pipe(
                Effect.flatMap(() => Effect.tryPromise({ try: () => canvas.convertToBlob({ type: mime }), catch: MediaError.of({ _tag: 'Unsupported' }, mime) })),
                Effect.map(({ type }) => type === mime),
                Effect.orElseSucceed(() => false),
            );
        },
        { concurrency: 'unbounded' },
    ).pipe(
        Effect.map((mimes) => new Set(mimes)),
        Effect.cached,
        Effect.runSync,
    );
    static readonly encode = Effect.fn('Encoder.encode')(function* (
        source: ImageBitmap,
        { width, mime, quality, crop, subject }: (typeof Rendition.Ladder.Type)['formats'][number] & { readonly width: number; readonly crop?: { readonly aspect: number; readonly focus?: typeof Rendition.Focus.Type }; readonly subject: string },
    ) {
        const aspect = crop?.aspect ?? source.width / source.height;
        const focus = crop?.focus ?? { x: 0.5, y: 0.5 };
        const span = { width: Math.min(source.width, source.height * aspect), height: Math.min(source.height, source.width / aspect) };
        const canvas = new OffscreenCanvas(width, Math.max(1, Math.round(width / aspect)));
        const context = yield* Effect.mapError(Effect.fromNullishOr(canvas.getContext('2d', { colorSpace: 'display-p3' })), MediaError.of({ _tag: 'Unsupported' }, subject));
        context.imageSmoothingQuality = 'high';
        context.drawImage(source, focus.x * (source.width - span.width), focus.y * (source.height - span.height), span.width, span.height, 0, 0, canvas.width, canvas.height);
        const options = quality === undefined ? {} : { quality };
        const blob = (yield* Encoder.formats).has(mime)
            ? yield* Effect.tryPromise({ try: () => canvas.convertToBlob({ type: mime, ...options }), catch: MediaError.of({ _tag: 'Unreadable' }, subject) })
            : yield* (yield* Effect.serviceOption(Encoder)).pipe(
                  Option.flatMapNullishOr((encoders) => encoders[mime]),
                  Option.match({
                      onNone: () => MediaError.of({ _tag: 'Unsupported' }, subject)(),
                      onSome: (loaded) =>
                          loaded.pipe(
                              Effect.flatMap((encode) => Effect.tryPromise({ try: () => encode(context.getImageData(0, 0, canvas.width, canvas.height, { colorSpace: 'srgb' }), options), catch: MediaError.of({ _tag: 'Unreadable' }, subject) })),
                              Effect.map((encoded) => new Blob([encoded], { type: mime })),
                          ),
                  }),
              );
        return { rendition: Rendition.make({ width: canvas.width, height: canvas.height, mime, size: ByteSize.bytes(blob.size) }), blob };
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Encoder };
