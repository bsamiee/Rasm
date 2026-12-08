import { Array, Data, Duration, Effect, Match, Option, Schema, type Scope, String, type Types } from 'effect';
import { MediaError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type MediaAsset = Data.TaggedEnum<{
    readonly Image: { readonly width: number; readonly height: number; readonly renditions: readonly { readonly width: number; readonly file: File }[] };
    readonly Video: { readonly width: number; readonly height: number; readonly duration: Duration.Duration };
    readonly Audio: { readonly duration: Duration.Duration };
    readonly Pdf: { readonly pages: Array.NonEmptyReadonlyArray<{ readonly width: number; readonly height: number; readonly label?: string | undefined }> };
}>;

// --- [MODELS] --------------------------------------------------------------------------

class Scaling extends Schema.Class<Scaling, { readonly brand: unique symbol }>('Scaling')({ minimumWidth: Schema.Finite.check(Schema.isGreaterThan(0)), ratio: Schema.Finite.check(Schema.isGreaterThan(1)) }) {
    nextWidth(width: number): number {
        return Math.floor(width / this.ratio);
    }
}

const Cases = Data.taggedEnum<MediaAsset>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const objectUrl = (blob: Blob): Effect.Effect<string, never, Scope.Scope> =>
    Effect.acquireRelease(
        Effect.sync(() => URL.createObjectURL(blob)),
        (created) => Effect.sync(() => URL.revokeObjectURL(created)),
    );

const bitmap = (source: ImageBitmapSource, subject: string, options?: ImageBitmapOptions): Effect.Effect<ImageBitmap, MediaError, Scope.Scope> =>
    Effect.acquireRelease(Effect.tryPromise({ try: () => createImageBitmap(source, options), catch: MediaError.of({ _tag: 'Unreadable' }, subject) }), (opened) => Effect.sync(() => opened.close()));

const rendition = Effect.fn('MediaAsset.rendition')(function* (source: ImageBitmapSource, { width, subject, ...encoding }: ImageEncodeOptions & { readonly width: number; readonly subject: string }) {
    const unsupported = MediaError.of({ _tag: 'Unsupported' }, subject);
    const resized = yield* bitmap(source, subject, { resizeWidth: width, resizeQuality: 'high' });
    const canvas = new OffscreenCanvas(resized.width, resized.height);
    const context = yield* Effect.mapError(Effect.fromNullishOr(canvas.getContext('bitmaprenderer')), unsupported);
    context.transferFromImageBitmap(resized);
    return yield* Effect.tryPromise({ try: () => canvas.convertToBlob(encoding), catch: unsupported });
}, Effect.scoped);

const probeMedia = <K extends 'audio' | 'video', A>(tag: K, file: File, read: (element: HTMLElementTagNameMap[K]) => Option.Option<A>): Effect.Effect<A, MediaError> =>
    Effect.scoped(
        Effect.gen(function* () {
            const unreadable = MediaError.of({ _tag: 'Unreadable' }, file.name);
            const url = yield* objectUrl(file);
            const element = yield* Effect.acquireRelease(
                Effect.sync(() => Object.assign(document.createElement(tag), { preload: 'metadata' })),
                (opened) =>
                    Effect.sync(() => {
                        opened.removeAttribute('src');
                        opened.load();
                    }),
            );
            return yield* Effect.callback<A, MediaError>((resume, signal) => {
                const options = { once: true, signal };
                element.addEventListener('loadedmetadata', () => resume(read(element).pipe(Effect.fromOption(unreadable))), options);
                element.addEventListener('error', () => resume(unreadable(element.error)), options);
                element.setAttribute('src', url);
            });
        }),
    );

const probe = Effect.fn('MediaAsset.probe')(function* (file: File, { scaling, concurrency, ...encoding }: ImageEncodeOptions & { readonly scaling: Scaling; readonly concurrency: Types.Concurrency }) {
    return yield* Match.value(file.type).pipe(
        Match.when(String.startsWith('image/'), () =>
            Effect.gen(function* () {
                const source = yield* bitmap(file, file.name);
                const widths = Array.unfold(scaling.nextWidth(source.width), (width) => (width >= scaling.minimumWidth ? Option.some([width, scaling.nextWidth(width)] as const) : Option.none()));
                const renditions = yield* Effect.forEach(widths, (width) => rendition(source, { ...encoding, width, subject: file.name }).pipe(Effect.map((blob) => ({ width, file: new File([blob], `${width}`, { type: blob.type }) }))), { concurrency });
                return Cases.Image({ width: source.width, height: source.height, renditions: renditions.filter((item) => item.file.size < file.size) });
            }).pipe(Effect.scoped),
        ),
        Match.when(String.startsWith('video/'), () =>
            probeMedia('video', file, (node) => Option.liftPredicate(node, (el) => el.videoWidth > 0 && el.videoHeight > 0 && Number.isFinite(el.duration)).pipe(Option.map((el) => Cases.Video({ width: el.videoWidth, height: el.videoHeight, duration: Duration.seconds(el.duration) })))),
        ),
        Match.when(String.startsWith('audio/'), () => probeMedia('audio', file, (node) => Option.liftPredicate(node.duration, Number.isFinite).pipe(Option.map((seconds) => Cases.Audio({ duration: Duration.seconds(seconds) }))))),
        Match.when('application/pdf', () =>
            Effect.tryPromise({ try: () => import('@rasm/pdf/pdfjs/viewer'), catch: MediaError.of({ _tag: 'Unavailable' }, file.name) }).pipe(
                Effect.flatMap(({ Pdf }) => Pdf.pages(file, { concurrency })),
                Effect.map((pages) => Cases.Pdf({ pages })),
            ),
        ),
        Match.orElse(() => MediaError.of({ _tag: 'Unsupported' }, file.name)()),
    );
});

const srcSet = ({ width, renditions }: { readonly width: number; readonly renditions?: readonly { readonly width: number }[] | undefined }, url: (width?: number) => string): string | undefined =>
    renditions === undefined ? undefined : [...renditions.map((item) => `${url(item.width)} ${item.width}w`), `${url()} ${width}w`].join(', ');

// --- [COMPOSITION] ---------------------------------------------------------------------

const MediaAsset = Object.assign(probe, { Scaling, objectUrl, bitmap, rendition, srcSet });

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaAsset };
