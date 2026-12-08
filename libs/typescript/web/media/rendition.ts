import { Array, ByteSize, Duration, Effect, Equivalence, Exit, Option, Record, Schema, type Scope, Struct } from 'effect';
import { MediaError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

const extent = Schema.Int.check(Schema.isGreaterThan(0));
const unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

class Rendition extends Schema.Class<Rendition, { readonly brand: unique symbol }>('Rendition')({
    width: extent,
    height: extent,
    mime: Schema.TemplateLiteral(['image/', Schema.String]),
    size: Schema.ByteSize,
}) {
    // --- [FALLBACKS]

    static readonly #fallbacks = Record.map(
        {
            'image/avif': Option.some(() => import('@jsquash/avif/encode.js')),
            'image/webp': Option.some(() => import('@jsquash/webp/encode.js')),
            'image/jpeg': Option.none(),
            'image/png': Option.none(),
        },
        (loader: Option.Option<() => Promise<{ readonly init: () => Promise<unknown>; readonly default: (pixels: ImageData, options: { readonly quality?: number }) => Promise<ArrayBuffer> }>>, mime) =>
            Option.map(loader, (load) =>
                Effect.tryPromise({ try: load, catch: MediaError.of({ _tag: 'Unavailable' }, mime) }).pipe(
                    Effect.tap((codec) => Effect.tryPromise({ try: () => codec.init(), catch: MediaError.of({ _tag: 'Unavailable' }, mime) })),
                    Effect.map((codec) => codec.default),
                    Effect.cachedWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
                    Effect.runSync,
                ),
            ),
    );

    // --- [TARGETS]

    static readonly Focus = class Focus extends Schema.Opaque<Focus>()(Schema.Struct({ x: unit, y: unit }).pipe(Schema.brand('Rendition.Focus'))) {};
    static readonly Ladder = class Ladder extends Schema.Opaque<Ladder>()(
        Schema.Struct({
            minimumWidth: extent,
            ratio: Schema.Finite.check(Schema.isGreaterThan(1)),
            formats: Schema.NonEmptyArray(Schema.Struct({ mime: Schema.Literals(Struct.keys(Rendition.#fallbacks)), quality: Schema.optionalKey(unit) })).check(
                Schema.makeFilter((formats) => Array.dedupeWith(formats, Equivalence.Struct({ mime: Equivalence.String })).length === formats.length, { expected: 'one row per format' }),
            ),
        }).pipe(Schema.brand('Rendition.Ladder')),
    ) {};
    static readonly widths = ({ minimumWidth, ratio }: typeof Rendition.Ladder.Type, width: number): readonly number[] => Array.unfold(0, (step) => Option.liftPredicate(Math.floor(width / ratio ** step), (scaled) => scaled >= minimumWidth).pipe(Option.map((scaled) => [scaled, step + 1] as const)));

    // --- [CODING]

    static readonly decode = (source: ImageBitmapSource, subject: string, options?: ImageBitmapOptions): Effect.Effect<ImageBitmap, MediaError, Scope.Scope> =>
        Effect.acquireRelease(Effect.tryPromise({ try: () => createImageBitmap(source, options), catch: MediaError.of({ _tag: 'Unreadable' }, subject) }), (opened) => Effect.sync(() => opened.close()));
    static readonly formats: Effect.Effect<ReadonlySet<(typeof Rendition.Ladder.Type)['formats'][number]['mime']>> = Effect.filter(
        Struct.keys(Rendition.#fallbacks),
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
    static readonly encode = Effect.fn('Rendition.encode')(function* (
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
        const blob = (yield* Rendition.formats).has(mime)
            ? yield* Effect.tryPromise({ try: () => canvas.convertToBlob({ type: mime, ...(quality === undefined ? {} : { quality }) }), catch: MediaError.of({ _tag: 'Unreadable' }, subject) })
            : yield* Option.match(Rendition.#fallbacks[mime], {
                  onNone: () => MediaError.of({ _tag: 'Unsupported' }, subject)(),
                  onSome: (loaded) =>
                      loaded.pipe(
                          Effect.flatMap((encode) => Effect.tryPromise({ try: () => encode(context.getImageData(0, 0, canvas.width, canvas.height, { colorSpace: 'srgb' }), quality === undefined ? {} : { quality: quality * 100 }), catch: MediaError.of({ _tag: 'Unreadable' }, subject) })),
                          Effect.map((encoded) => new Blob([encoded], { type: mime })),
                      ),
              });
        return { rendition: Rendition.make({ width: canvas.width, height: canvas.height, mime, size: ByteSize.bytes(blob.size) }), blob };
    });

    // --- [MARKUP]

    static readonly srcset = <R extends Pick<Rendition, 'width'>>(renditions: readonly R[], url: (rendition: R) => string): string => renditions.map((rendition) => `${url(rendition)} ${rendition.width}w`).join(', ');
    static readonly sources = <R extends Pick<Rendition, 'mime'>>(renditions: readonly R[]) => Record.values(Array.groupBy(renditions, (rendition): string => rendition.mime)).map((group) => ({ mime: Array.headNonEmpty(group).mime, renditions: group }));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rendition };
