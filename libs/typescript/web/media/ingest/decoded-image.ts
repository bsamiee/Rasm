import { Array, ByteSize, Context, Effect, Number, Option, Predicate, type Record, type Scope, Stream, Struct, type Types } from 'effect';
import { rgbaToThumbHash } from 'thumbhash';
import { WebMediaError } from '#/errors';
import { Placeholder } from '#/placeholder';
import { Rendition } from '#/rendition';

// --- [TYPES] ---------------------------------------------------------------------------

type Mime = (typeof Rendition.Format.Type)['mime'];

type Encoding = { readonly quality?: number | 'lossless'; readonly effort?: number; readonly progressive?: boolean };

type Drawing = { readonly crop?: { readonly aspect: number; readonly focalPoint?: typeof Rendition.FocalPoint.Type } | undefined; readonly colorSpace?: PredefinedColorSpace | undefined; readonly resizeQuality?: ResizeQuality | undefined };

class DecodedImage {
    readonly bitmap: ImageBitmap;
    readonly subject: string;

    private constructor(bitmap: ImageBitmap, subject: string) {
        this.bitmap = bitmap;
        this.subject = subject;
    }

    static readonly Encoders = Context.Reference<Partial<Record.ReadonlyRecord<Mime, Effect.Effect<(pixels: ImageData, encoding: Encoding) => Promise<ArrayBuffer>, WebMediaError>>>>('@rasm/web-media/ingest/decoded-image/Encoders', { defaultValue: () => ({}) });

    static readonly #canvasFormats = Effect.filter(
        Struct.keys(Rendition.Format.cases),
        (type) => {
            const canvas = new OffscreenCanvas(1, 1);
            canvas.getContext('2d');
            return Effect.map(
                Effect.promise(() => canvas.convertToBlob({ type })),
                (blob) => blob.type === type,
            );
        },
        { concurrency: 'unbounded' },
    ).pipe(
        Effect.map((types) => new Set(types)),
        Effect.cached,
        Effect.runSync,
    );

    static readonly formats: Effect.Effect<ReadonlySet<Mime>> = Effect.gen(function* () {
        const encoders = yield* DecodedImage.Encoders;
        return (yield* DecodedImage.#canvasFormats).union(new Set(Struct.keys(encoders)));
    });

    static readonly decode = (source: ImageBitmapSource, subject: string, options?: ImageBitmapOptions): Effect.Effect<DecodedImage, WebMediaError, Scope.Scope> =>
        Effect.acquireRelease(Effect.tryPromise({ try: () => createImageBitmap(source, options), catch: WebMediaError.from({ _tag: 'Unreadable' }, subject) }), (bitmap) => Effect.sync(() => bitmap.close())).pipe(Effect.map((bitmap) => new DecodedImage(bitmap, subject)));

    #draw<A>(width: number, height: number, { crop, colorSpace = 'display-p3', resizeQuality = 'high' }: Drawing, read: (context: OffscreenCanvasRenderingContext2D) => Promise<A>) {
        return Effect.gen({ self: this }, function* () {
            const { bitmap, subject } = this;
            const { aspect, focalPoint = { x: 0.5, y: 0.5 } } = crop ?? { aspect: bitmap.width / bitmap.height };
            const span = { width: Number.min(bitmap.width, bitmap.height * aspect), height: Number.min(bitmap.height, bitmap.width / aspect) };
            const canvas = yield* Effect.acquireRelease(
                Effect.sync(() => new OffscreenCanvas(width, height)),
                (drawn) => Effect.sync(() => Object.assign(drawn, { width: 0, height: 0 })),
            );
            const context = yield* Effect.mapError(Effect.fromNullishOr(canvas.getContext('2d', { colorSpace })), WebMediaError.from({ _tag: 'Unsupported' }, subject));
            return yield* Effect.tryPromise({
                try: () => {
                    Object.assign(context, resizeQuality === 'pixelated' ? { imageSmoothingEnabled: false } : { imageSmoothingQuality: resizeQuality });
                    context.drawImage(bitmap, focalPoint.x * (bitmap.width - span.width), focalPoint.y * (bitmap.height - span.height), span.width, span.height, 0, 0, width, height);
                    return read(context);
                },
                catch: WebMediaError.from({ _tag: 'Unreadable' }, subject),
            });
        }).pipe(Effect.scoped);
    }

    readonly sample = Effect.fn('DecodedImage.sample')({ self: this }, function* ({ max, colorSpace }: { readonly max: number } & Pick<Drawing, 'colorSpace'>) {
        const scale = Number.min(1, max / Number.max(this.bitmap.width, this.bitmap.height));
        const width = Number.max(1, Math.round(this.bitmap.width * scale));
        const height = Number.max(1, Math.round(this.bitmap.height * scale));
        return yield* this.#draw(width, height, { colorSpace }, (context) => Promise.resolve(context.getImageData(0, 0, width, height)));
    });

    readonly placeholder = Effect.suspend(() => this.sample({ max: 100, colorSpace: 'srgb' })).pipe(Effect.map(({ width, height, data }) => Placeholder.make({ hash: rgbaToThumbHash(width, height, data) })));

    readonly encode = Effect.fn('DecodedImage.encode')({ self: this }, function* ({ width, crop, colorSpace, resizeQuality, ...format }: typeof Rendition.Format.Type & Drawing & { readonly width: number }) {
        const { mime, ...encoding }: { readonly mime: Mime } & Encoding = format;
        const { quality, effort, progressive = false } = encoding;
        const written = (yield* DecodedImage.#canvasFormats).has(mime) && quality !== 'lossless' && effort === undefined && !progressive;
        const encode = yield* written ? Effect.undefined : ((yield* DecodedImage.Encoders)[mime] ?? WebMediaError.of({ _tag: 'Unsupported' }, this.subject));
        const height = Number.max(1, Math.round(width / (crop?.aspect ?? this.bitmap.width / this.bitmap.height)));
        const blob = yield* this.#draw(width, height, { crop, colorSpace: encode === undefined ? colorSpace : 'srgb', resizeQuality }, (context) =>
            encode === undefined ? context.canvas.convertToBlob({ type: mime, ...(Predicate.isNumber(quality) && { quality }) }) : encode(context.getImageData(0, 0, width, height), encoding).then((bytes) => new Blob([bytes], { type: mime })),
        );
        return { rendition: Rendition.make({ width, height, mime, size: ByteSize.bytes(blob.size) }), blob };
    });

    readonly renditions = Effect.fn('DecodedImage.renditions')({ self: this }, function* (ladder: typeof Rendition.Ladder.Type, { original, concurrency = 1 }: { readonly original?: Blob | undefined; readonly concurrency?: Types.Concurrency | undefined } = {}) {
        const { width: native } = this.bitmap;
        const ladders = yield* Effect.forEach(
            ladder.formats,
            (format) =>
                Stream.unfold<readonly Pick<Rendition, 'width' | 'size'>[], Effect.Success<ReturnType<DecodedImage['encode']>>, WebMediaError, never>(original?.type === format.mime ? [{ width: native, size: ByteSize.bytes(original.size) }] : [], (rungs) =>
                    Option.match(Rendition.next(ladder, native, rungs), { onNone: () => Effect.undefined, onSome: (width) => Effect.map(this.encode({ ...format, width }), (encoded) => [encoded, Array.append(rungs, encoded.rendition)] as const) }),
                ).pipe(Stream.runCollect),
            { concurrency },
        );
        return Array.flatten(ladders).filter(({ blob }) => original === undefined || blob.size < original.size);
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DecodedImage };
