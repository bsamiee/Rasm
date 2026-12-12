import { ByteSize, Context, Effect, Function, Option, type Record, type Scope, Semaphore, SynchronizedRef } from 'effect';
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

// --- [SERVICES] ------------------------------------------------------------------------

const detected = SynchronizedRef.makeUnsafe(Option.none<ReadonlySet<typeof Rendition.Format.Type>>());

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
            (surface) =>
                surface.#semaphore.withPermit(
                    Effect.sync(() => {
                        Object.assign(surface.#canvas, { width: 0, height: 0 });
                    }),
                ),
        );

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
    static readonly Surface = Surface;
    static readonly decode = (source: ImageBitmapSource, subject: string, options?: ImageBitmapOptions): Effect.Effect<ImageBitmap, MediaError, Scope.Scope> =>
        Effect.acquireRelease(Effect.tryPromise({ try: () => createImageBitmap(source, options), catch: MediaError.from({ _tag: 'Unreadable' }, subject) }), (opened) => Effect.sync(() => opened.close()));
    static readonly formats: Effect.Effect<ReadonlySet<typeof Rendition.Format.Type>> = SynchronizedRef.modifyEffect(
        detected,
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
        const scale = Math.min(1, max / Math.max(source.width, source.height));
        const width = Math.max(1, Math.round(source.width * scale));
        const height = Math.max(1, Math.round(source.height * scale));
        const surface = yield* resolveSurface(target);
        return yield* surface.render(width, height, (_canvas, context) =>
            Effect.sync(() => {
                context.drawImage(source, 0, 0, width, height);
                return context.getImageData(0, 0, width, height);
            }),
        );
    }, Effect.scoped);
    static readonly encode = Effect.fn('Encoder.encode')(function* (source: ImageBitmap, { width, mime, quality, crop, ...target }: EncodeOptions) {
        const wasm = (yield* Encoder.formats).has(mime)
            ? Option.none()
            : Option.some(
                  yield* (yield* Effect.serviceOption(Encoder)).pipe(
                      Option.flatMapNullishOr((encoders) => encoders[mime]),
                      Option.match({ onNone: () => MediaError.of({ _tag: 'Unsupported' }, target.subject), onSome: Function.identity }),
                  ),
              );
        const aspect = crop?.aspect ?? source.width / source.height;
        const focus = crop?.focus ?? { x: 0.5, y: 0.5 };
        const span = { width: Math.min(source.width, source.height * aspect), height: Math.min(source.height, source.width / aspect) };
        const height = Math.max(1, Math.round(width / aspect));
        const surface = yield* resolveSurface(target);
        const options = quality === undefined ? {} : { quality };
        const blob = yield* surface.render(width, height, (canvas, context) => {
            context.drawImage(source, focus.x * (source.width - span.width), focus.y * (source.height - span.height), span.width, span.height, 0, 0, width, height);
            return Option.match(wasm, {
                onNone: () => Effect.tryPromise({ try: () => canvas.convertToBlob({ type: mime, ...options }), catch: MediaError.from({ _tag: 'Unreadable' }, target.subject) }),
                onSome: (run) => Effect.map(Effect.tryPromise({ try: () => run(context.getImageData(0, 0, width, height, { colorSpace: 'srgb' }), options), catch: MediaError.from({ _tag: 'Unreadable' }, target.subject) }), (encoded) => new Blob([encoded], { type: mime })),
            });
        });
        return { rendition: Rendition.make({ width, height, mime, size: ByteSize.bytes(blob.size) }), blob };
    }, Effect.scoped);
    static readonly transcode = Effect.fn('Encoder.transcode')(function* (source: ImageBitmapSource, { resizeQuality = 'high', ...options }: EncodeOptions & { readonly resizeQuality?: ResizeQuality | undefined }) {
        const bitmap = yield* Encoder.decode(source, options.subject, options.crop === undefined ? { resizeWidth: options.width, resizeQuality } : undefined);
        return yield* Encoder.encode(bitmap, options);
    }, Effect.scoped);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveSurface = ({ surface, colorSpace, subject }: TargetOptions): Effect.Effect<Surface, MediaError, Scope.Scope> =>
    surface === undefined
        ? Surface.make({ colorSpace, subject })
        : Effect.filterOrFail(
              Effect.succeed(surface),
              (held) => colorSpace === undefined || held.colorSpace === colorSpace,
              () => MediaError.of({ _tag: 'Unsupported' }, subject),
          );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Encoder };
