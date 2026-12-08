import { Array, ByteSize, Context, Effect, Equivalence, Option, Record, Schema, type Scope } from 'effect';
import { MediaError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

const extent = Schema.Int.check(Schema.isGreaterThan(0));
const unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const format = Schema.Literals(['image/avif', 'image/webp', 'image/jpeg', 'image/png']);
class Encoders extends Context.Service<Encoders, Partial<Record.ReadonlyRecord<typeof format.Type, Effect.Effect<(pixels: ImageData, options: Pick<ImageEncodeOptions, 'quality'>) => Promise<ArrayBuffer>, MediaError>>>>()('@rasm/web-media/rendition/Encoders') {}

class Rendition extends Schema.Class<Rendition, { readonly brand: unique symbol }>('Rendition')({
    width: extent,
    height: extent,
    mime: Schema.TemplateLiteral(['image/', Schema.String]),
    size: Schema.ByteSize,
}) {
    // --- [TARGETS]

    static readonly Focus = class Focus extends Schema.Opaque<Focus>()(Schema.Struct({ x: unit, y: unit }).pipe(Schema.brand('Rendition.Focus'))) {};
    static readonly Ladder = class Ladder extends Schema.Opaque<Ladder>()(
        Schema.Struct({
            minimumWidth: extent,
            ratio: Schema.Finite.check(Schema.isGreaterThan(1)),
            formats: Schema.NonEmptyArray(Schema.Struct({ mime: format, quality: Schema.optionalKey(unit) })).check(Schema.makeFilter((formats) => Array.dedupeWith(formats, Equivalence.Struct({ mime: Equivalence.String })).length === formats.length, { expected: 'one row per format' })),
        }).pipe(Schema.brand('Rendition.Ladder')),
    ) {};
    static readonly widths = ({ minimumWidth, ratio }: typeof Rendition.Ladder.Type, width: number): readonly number[] => Array.unfold(0, (step) => Option.liftPredicate(Math.floor(width / ratio ** step), (scaled) => scaled >= minimumWidth).pipe(Option.map((scaled) => [scaled, step + 1] as const)));

    // --- [CODING]

    static readonly Encoders = Encoders;
    static readonly decode = (source: ImageBitmapSource, subject: string, options?: ImageBitmapOptions): Effect.Effect<ImageBitmap, MediaError, Scope.Scope> =>
        Effect.acquireRelease(Effect.tryPromise({ try: () => createImageBitmap(source, options), catch: MediaError.of({ _tag: 'Unreadable' }, subject) }), (opened) => Effect.sync(() => opened.close()));
    static readonly formats: Effect.Effect<ReadonlySet<typeof format.Type>> = Effect.filter(
        format.literals,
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
        const options = quality === undefined ? {} : { quality };
        const blob = (yield* Rendition.formats).has(mime)
            ? yield* Effect.tryPromise({ try: () => canvas.convertToBlob({ type: mime, ...options }), catch: MediaError.of({ _tag: 'Unreadable' }, subject) })
            : yield* (yield* Effect.serviceOption(Encoders)).pipe(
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

    // --- [MARKUP]

    static readonly srcset = <R extends Pick<Rendition, 'width'>>(renditions: readonly R[], url: (rendition: R) => string): string => renditions.map((rendition) => `${url(rendition)} ${rendition.width}w`).join(', ');
    static readonly sources = <R extends Pick<Rendition, 'mime'>>(renditions: readonly R[]) => Record.values(Array.groupBy(renditions, (rendition): string => rendition.mime)).map((group) => ({ mime: Array.headNonEmpty(group).mime, renditions: group }));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rendition };
