import { Array, ByteSize, Context, Effect, Function, Number, Option, Predicate, Record, type Scope, Semaphore, Struct, SynchronizedRef, UndefinedOr } from 'effect';
import { MediaError } from '#/errors';
import { Rendition } from '#/rendition';

// --- [TYPES] ---------------------------------------------------------------------------

type TargetOptions = {
    readonly colorSpace?: PredefinedColorSpace | undefined;
    readonly surface?: Surface | undefined;
    readonly subject: string;
};

type EncodeOptions = (typeof Rendition.Ladder.Type)['formats'][number] &
    TargetOptions & {
        readonly width: number;
        readonly crop?: { readonly aspect: number; readonly focus?: typeof Rendition.Focus.Type } | undefined;
    };

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXTENT_KEYS = [
    ['naturalWidth', 'naturalHeight'],
    ['videoWidth', 'videoHeight'],
    ['displayWidth', 'displayHeight'],
    ['width', 'height'],
] as const;

// --- [SERVICES] ------------------------------------------------------------------------

class Surface {
    readonly colorSpace: PredefinedColorSpace;
    readonly #canvas: OffscreenCanvas;
    readonly #context: OffscreenCanvasRenderingContext2D;
    readonly #semaphore: Semaphore.Semaphore;

    private constructor(canvas: OffscreenCanvas, context: OffscreenCanvasRenderingContext2D, colorSpace: PredefinedColorSpace) {
        this.#canvas = canvas;
        this.#context = context;
        this.colorSpace = colorSpace;
        this.#semaphore = Semaphore.makeUnsafe(1);
    }

    static readonly make = ({ colorSpace = 'display-p3', subject = '@rasm/web-media/ingest/encoder' }: Pick<TargetOptions, 'colorSpace'> & { readonly subject?: string | undefined } = {}): Effect.Effect<Surface, MediaError, Scope.Scope> =>
        Effect.acquireRelease(
            Effect.sync(() => new OffscreenCanvas(1, 1)).pipe(
                Effect.flatMap((canvas) =>
                    Effect.mapBoth(Effect.fromNullishOr(canvas.getContext('2d', { colorSpace })), {
                        onSuccess: (context) => new Surface(canvas, context, colorSpace),
                        onFailure: MediaError.from({ _tag: 'Unsupported' }, subject),
                    }),
                ),
            ),
            (surface) => surface.#semaphore.withPermit(Effect.sync(() => surface.#release())),
        );

    #release(): void {
        this.#canvas.width = 0;
        this.#canvas.height = 0;
    }

    render<A, E, R>(width: number, height: number, run: (canvas: OffscreenCanvas, context: OffscreenCanvasRenderingContext2D) => Effect.Effect<A, E, R>): Effect.Effect<A, E, R> {
        return this.#semaphore.withPermit(
            Effect.suspend(() =>
                (this.#canvas.width === width && this.#canvas.height === height
                    ? Effect.sync(() => this.#context.clearRect(0, 0, width, height))
                    : Effect.sync(() => {
                          this.#canvas.width = width;
                          this.#canvas.height = height;
                      })
                ).pipe(
                    Effect.andThen(
                        Effect.sync(() => {
                            this.#context.imageSmoothingQuality = 'high';
                        }),
                    ),
                    Effect.andThen(() => run(this.#canvas, this.#context)),
                ),
            ),
        );
    }
}

class Encoder extends Context.Service<Encoder, Partial<Record.ReadonlyRecord<typeof Rendition.Format.Type, Effect.Effect<(pixels: ImageData, options: Pick<ImageEncodeOptions, 'quality'>) => Promise<ArrayBuffer>, MediaError>>>>()('@rasm/web-media/ingest/encoder') {
    static readonly #detected = SynchronizedRef.makeUnsafe(Option.none<ReadonlySet<typeof Rendition.Format.Type>>());
    static readonly Surface = Surface;
    static readonly decode = (source: ImageBitmapSource, subject: string, options?: ImageBitmapOptions): Effect.Effect<ImageBitmap, MediaError, Scope.Scope> =>
        Effect.acquireRelease(Effect.tryPromise({ try: () => createImageBitmap(source, options), catch: MediaError.from({ _tag: 'Unreadable' }, subject) }), (opened) => Effect.sync(() => opened.close()));
    static readonly formats: Effect.Effect<ReadonlySet<typeof Rendition.Format.Type>> = SynchronizedRef.modifyEffect(
        Encoder.#detected,
        Option.match({
            onSome: (mimes) => Effect.succeed([mimes, Option.some(mimes)] as const),
            onNone: () =>
                Effect.filter(
                    Rendition.Format.literals,
                    Effect.fnUntraced(
                        function* (mime) {
                            const surface = yield* Surface.make({ colorSpace: 'srgb', subject: mime });
                            const blob = yield* surface.render(1, 1, (canvas) => Effect.tryPromise({ try: () => canvas.convertToBlob({ type: mime }), catch: MediaError.from({ _tag: 'Unsupported' }, mime) }));
                            return blob.type === mime;
                        },
                        Effect.scoped,
                        Effect.orElseSucceed(Function.constFalse),
                    ),
                    { concurrency: 'unbounded' },
                ).pipe(
                    Effect.map((mimes): ReadonlySet<typeof Rendition.Format.Type> => new Set(mimes)),
                    Effect.map((mimes) => [mimes, Option.some(mimes)] as const),
                ),
        }),
    );
    static readonly sample = Effect.fn('Encoder.sample')(function* (source: ImageBitmap, { max, ...target }: TargetOptions & { readonly max: number }) {
        const scale = Number.min(1, max / Number.max(source.width, source.height));
        const width = Number.max(1, Math.round(source.width * scale));
        const height = Number.max(1, Math.round(source.height * scale));
        const surface = yield* resolveSurface(target);
        return yield* surface.render(width, height, (_canvas, context) =>
            Effect.try({
                try: () => {
                    context.drawImage(source, 0, 0, width, height);
                    return context.getImageData(0, 0, width, height);
                },
                catch: MediaError.from({ _tag: 'Unreadable' }, target.subject),
            }),
        );
    }, Effect.scoped);
    static readonly encode = Effect.fn('Encoder.encode')(function* (source: ImageBitmap, { width, mime, quality, crop, ...target }: EncodeOptions) {
        const native = yield* Encoder.formats;
        const encoders = yield* Effect.serviceOption(Encoder);
        const wasm = native.has(mime)
            ? Option.none()
            : yield* encoders.pipe(
                  Option.flatMapNullishOr((registry) => registry[mime]),
                  Option.match({
                      onNone: () => MediaError.of({ _tag: 'Unsupported' }, target.subject),
                      onSome: Effect.asSome,
                  }),
              );
        const aspect = crop?.aspect ?? source.width / source.height;
        const focus = crop?.focus ?? { x: 0.5, y: 0.5 };
        const span = cropSpan(source.width, source.height, aspect);
        const height = Number.max(1, Math.round(width / aspect));
        const surface = yield* resolveSurface(target);
        const options = Record.getSomes({ quality: Option.fromUndefinedOr(quality) });
        const unreadable = MediaError.from({ _tag: 'Unreadable' }, target.subject);
        const blob = yield* surface.render(width, height, (canvas, context) =>
            Effect.try({
                try: () => {
                    context.drawImage(source, focus.x * (source.width - span.width), focus.y * (source.height - span.height), span.width, span.height, 0, 0, width, height);
                },
                catch: unreadable,
            }).pipe(
                Effect.andThen(() =>
                    Option.match(wasm, {
                        onNone: () => Effect.tryPromise({ try: () => canvas.convertToBlob({ type: mime, ...options }), catch: unreadable }),
                        onSome: (run) =>
                            Effect.try({
                                try: () => context.getImageData(0, 0, width, height, { colorSpace: 'srgb' }),
                                catch: unreadable,
                            }).pipe(
                                Effect.flatMap((pixels) => Effect.tryPromise({ try: () => run(pixels, options), catch: unreadable })),
                                Effect.map((encoded) => new Blob([encoded], { type: mime })),
                            ),
                    }),
                ),
            ),
        );
        return { rendition: Rendition.make({ width, height, mime, size: ByteSize.bytes(blob.size) }), blob };
    }, Effect.scoped);
    static readonly transcode = Effect.fn('Encoder.transcode')(function* (source: ImageBitmapSource, { resizeQuality = 'high', ...options }: EncodeOptions & { readonly resizeQuality?: ResizeQuality | undefined }) {
        return yield* UndefinedOr.match(options.crop, {
            onUndefined: () => Encoder.decode(source, options.subject, { resizeWidth: options.width, resizeQuality }).pipe(Effect.flatMap((bitmap) => Encoder.encode(bitmap, options))),
            onDefined: (crop) => {
                const targetHeight = Number.max(1, Math.round(options.width / crop.aspect));
                const extent =
                    source instanceof Blob
                        ? Option.none()
                        : Array.findFirst(EXTENT_KEYS, ([w, h]) => (Predicate.hasProperty(source, w) && Predicate.hasProperty(source, h) && Predicate.isNumber(source[w]) && Predicate.isNumber(source[h]) && source[w] > 0 && source[h] > 0 ? Option.some({ width: source[w], height: source[h] }) : Option.none()));
                return Option.match(extent, {
                    onSome: ({ width, height }) => {
                        const span = cropSpan(width, height, crop.aspect);
                        const focus = crop.focus ?? { x: 0.5, y: 0.5 };
                        const sx = focus.x * (width - span.width);
                        const sy = focus.y * (height - span.height);
                        return Effect.acquireRelease(
                            Effect.tryPromise({
                                try: () => createImageBitmap(source, sx, sy, span.width, span.height, { resizeWidth: options.width, resizeHeight: targetHeight, resizeQuality }),
                                catch: MediaError.from({ _tag: 'Unreadable' }, options.subject),
                            }),
                            (opened) => Effect.sync(() => opened.close()),
                        ).pipe(Effect.flatMap((bitmap) => Encoder.encode(bitmap, Struct.omit(options, ['crop']))));
                    },
                    onNone: () =>
                        Effect.scoped(Encoder.decode(source, options.subject, { resizeHeight: targetHeight, resizeQuality }).pipe(Effect.flatMap((candidate) => (candidate.width >= options.width ? Effect.asSome(Encoder.encode(candidate, options)) : Effect.succeedNone)))).pipe(
                            Effect.flatMap(
                                Option.match({
                                    onSome: Effect.succeed,
                                    onNone: () => Encoder.decode(source, options.subject, { resizeWidth: options.width, resizeQuality }).pipe(Effect.flatMap((bitmap) => Encoder.encode(bitmap, options))),
                                }),
                            ),
                        ),
                });
            },
        });
    }, Effect.scoped);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const cropSpan = (width: number, height: number, aspect: number) => ({ width: Number.min(width, height * aspect), height: Number.min(height, width / aspect) });

const resolveSurface = ({ surface, colorSpace, subject }: TargetOptions): Effect.Effect<Surface, MediaError, Scope.Scope> =>
    UndefinedOr.match(surface, {
        onUndefined: () => Surface.make({ colorSpace, subject }),
        onDefined: (held) => (colorSpace === undefined || held.colorSpace === colorSpace ? Effect.succeed(held) : MediaError.of({ _tag: 'Unsupported' }, subject)),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Encoder };
