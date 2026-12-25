import { Array, ByteSize, Context, Duration, Effect, Exit, Function, Number, Option, Predicate, Record, type Scope, Stream, Struct, type Types } from 'effect';
import { rgbaToThumbHash } from 'thumbhash';
import { WebMediaError } from '#/errors';
import type { Ladder } from '#/ladder';
import { Placeholder } from '#/placeholder';
import { Rendition } from '#/rendition';

// --- [TYPES] ---------------------------------------------------------------------------

type Mime = (typeof Rendition.Format.Type)['mime'];

type EncodeOptions = Omit<(typeof Rendition.Format.cases)['image/jxl']['Type'], 'mime'>;

type DrawOptions = { readonly crop?: { readonly aspect: number; readonly focalPoint?: typeof Rendition.FocalPoint.Type } | undefined; readonly colorSpace?: PredefinedColorSpace | undefined; readonly resizeQuality?: ResizeQuality | undefined };

class DecodedImage {
    readonly bitmap: ImageBitmap;
    readonly subject: string;
    readonly #unreadable: (cause?: unknown) => WebMediaError;

    private constructor(bitmap: ImageBitmap, subject: string) {
        this.bitmap = bitmap;
        this.subject = subject;
        this.#unreadable = WebMediaError.from({ _tag: 'Unreadable' }, subject);
    }

    static readonly Encoders = Context.Reference<Partial<Record.ReadonlyRecord<Mime, Effect.Effect<(pixels: ImageData, encoding: EncodeOptions) => Promise<ArrayBuffer>, WebMediaError>>>>('@rasm/web-media/ingest/decoded-image/Encoders', { defaultValue: () => ({}) });

    static readonly #isCanvasFormat = Record.map(Rendition.Format.cases, (_format, type) =>
        Effect.tryPromise({
            try: () => {
                const canvas = new OffscreenCanvas(1, 1);
                canvas.getContext('2d');
                return canvas.convertToBlob({ type });
            },
            catch: WebMediaError.from({ _tag: 'Unavailable' }, type),
        }).pipe(
            Effect.map((blob) => blob.type === type),
            Effect.cachedWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
            Effect.runSync,
            Effect.orElseSucceed(Function.constFalse),
        ),
    );

    static readonly formats: Effect.Effect<ReadonlySet<Mime>> = Effect.gen(function* () {
        const isCanvasFormat = yield* Effect.filter(Struct.keys(DecodedImage.#isCanvasFormat), (type) => DecodedImage.#isCanvasFormat[type], { concurrency: 'unbounded' });
        return new Set([...isCanvasFormat, ...Struct.keys(yield* DecodedImage.Encoders)]);
    });

    static readonly decode = (source: ImageBitmapSource, subject: string, options?: ImageBitmapOptions): Effect.Effect<DecodedImage, WebMediaError, Scope.Scope> =>
        Effect.acquireRelease(Effect.tryPromise({ try: () => createImageBitmap(source, options), catch: WebMediaError.from({ _tag: 'Unreadable' }, subject) }), (bitmap) => Effect.sync(() => bitmap.close())).pipe(Effect.map((bitmap) => new DecodedImage(bitmap, subject)));

    readonly #draw = Effect.fnUntraced({ self: this }, function* (width: number, { crop, colorSpace = 'display-p3', resizeQuality = 'high' }: DrawOptions) {
        const { bitmap, subject } = this;
        const { aspect, focalPoint = { x: 0.5, y: 0.5 } } = crop ?? { aspect: bitmap.width / bitmap.height };
        const span = { width: Number.min(bitmap.width, bitmap.height * aspect), height: Number.min(bitmap.height, bitmap.width / aspect) };
        const canvas = yield* Effect.acquireRelease(
            Effect.sync(() => new OffscreenCanvas(Number.max(1, Math.round(width)), Number.max(1, Math.round(width / aspect)))),
            (surface) => Effect.sync(() => Object.assign(surface, { width: 0, height: 0 })),
        );
        const context = yield* Effect.mapError(Effect.fromNullishOr(canvas.getContext('2d', { colorSpace })), WebMediaError.from({ _tag: 'Unsupported' }, subject));
        Object.assign(context, resizeQuality === 'pixelated' ? { imageSmoothingEnabled: false } : { imageSmoothingQuality: resizeQuality });
        yield* Effect.try({ try: () => context.drawImage(bitmap, focalPoint.x * (bitmap.width - span.width), focalPoint.y * (bitmap.height - span.height), span.width, span.height, 0, 0, canvas.width, canvas.height), catch: this.#unreadable });
        return context;
    });

    readonly sample = Effect.fn('DecodedImage.sample')(
        { self: this },
        function* ({ maxSize, colorSpace }: { readonly maxSize: number } & Pick<DrawOptions, 'colorSpace'>) {
            const { width, height } = this.bitmap;
            const context = yield* this.#draw(width * Number.min(1, maxSize / Number.max(width, height)), { colorSpace });
            return yield* Effect.try({ try: () => context.getImageData(0, 0, context.canvas.width, context.canvas.height), catch: this.#unreadable });
        },
        Effect.scoped,
    );

    readonly placeholder = Effect.map(this.sample({ maxSize: 100, colorSpace: 'srgb' }), ({ width, height, data }) => Placeholder.make({ hash: rgbaToThumbHash(width, height, data) }));

    readonly encode = Effect.fn('DecodedImage.encode')(
        { self: this },
        function* ({ width: target, crop, colorSpace, resizeQuality, ...format }: typeof Rendition.Format.Type & DrawOptions & { readonly width: number }) {
            const { mime, ...encoding }: { readonly mime: Mime } & EncodeOptions = format;
            const { quality, effort, progressive } = encoding;
            const { [mime]: encoder } = yield* DecodedImage.Encoders;
            const encode = quality !== 'lossless' && effort === undefined && progressive === undefined && (yield* DecodedImage.#isCanvasFormat[mime]) ? undefined : yield* encoder ?? WebMediaError.of({ _tag: 'Unsupported' }, this.subject);
            const context = yield* this.#draw(target, { crop, colorSpace: encode === undefined ? colorSpace : 'srgb', resizeQuality });
            const { width, height } = context.canvas;
            const blob = yield* encode === undefined
                ? Effect.tryPromise({ try: () => context.canvas.convertToBlob({ type: mime, ...(Predicate.isNumber(quality) && { quality }) }), catch: this.#unreadable })
                : Effect.map(Effect.tryPromise({ try: () => encode(context.getImageData(0, 0, width, height), encoding), catch: this.#unreadable }), (bytes) => new Blob([bytes], { type: mime }));
            return { rendition: Rendition.make({ width, height, mime, size: ByteSize.bytes(blob.size) }), blob };
        },
        Effect.scoped,
    );

    readonly renditions = Effect.fn('DecodedImage.renditions')({ self: this }, function* (ladder: Ladder, { original, concurrency = 1 }: { readonly original?: Blob | undefined; readonly concurrency?: Types.Concurrency | undefined } = {}) {
        const { width: sourceWidth } = this.bitmap;
        const encoded = yield* Effect.forEach(
            ladder.formats,
            (format) =>
                Stream.unfold<readonly Pick<Rendition, 'width' | 'size'>[], Effect.Success<ReturnType<DecodedImage['encode']>>, WebMediaError, never>(original?.type === format.mime ? [{ width: sourceWidth, size: ByteSize.bytes(original.size) }] : [], (rungs) =>
                    Option.match(ladder.nextWidth(sourceWidth, rungs), { onNone: () => Effect.undefined, onSome: (width) => Effect.map(this.encode({ ...format, width }), (rung) => [rung, Array.append(rungs, rung.rendition)] as const) }),
                ).pipe(Stream.runCollect),
            { concurrency },
        );
        return Array.flatten(encoded).filter(({ blob }) => original === undefined || blob.size < original.size);
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DecodedImage };
