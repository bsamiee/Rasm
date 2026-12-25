import { Quad } from '@rasm/vector/primitives/quad';
import { Array, Context, Data, Duration, Effect, Equal, Exit, Hash, Layer, Match, Number, Option, Pool, Predicate, RcMap, RcRef, Schema, Scope, Stream, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Rpc, RpcClient, type RpcClientError, RpcGroup, RpcServer, RpcWorker } from 'effect/rpc';
import { Transferable, type WorkerRunner } from 'effect/workers';
import { PageInventory } from '#/content/page-inventory';
import { Raster } from '#/content/raster';
import { TextLayout } from '#/content/text-layout';
import { PdfDocument } from '#/document';
import { PdfError } from '#/errors';
import { Recognition } from '#/ocr/recognition';
import { Recognizer } from '#/ocr/recognizer';
import { terminateWorkers } from '#/worker/terminate-workers';

// --- [TYPES] ---------------------------------------------------------------------------

type WorkerFailure = PdfError | RpcClientError.RpcClientError;

type Opener<Source> = (source: Source, options?: { readonly password?: string }) => Effect.Effect<PdfDocument, PdfError, Scope.Scope>;

const Id = { id: Schema.String.check(Schema.isUUID(7)) };

const Bytes = Schema.instanceOf<abstract new () => Uint8Array>(Uint8Array).pipe(Transferable.schema(({ buffer }) => (buffer instanceof ArrayBuffer ? [buffer] : [])));

const Model = Schema.Union([Schema.String, Schema.instanceOf(ArrayBuffer).pipe(Transferable.schema(Array.empty))]);

const RecognizerSettings = Schema.TaggedUnion({ Paddle: { model: Schema.StructWithRest(Schema.Struct(Struct.Record(['detection', 'recognition', 'charactersDictionary', 'layout'], Model)), [Schema.Record(Schema.String, Model)]) }, Vision: { options: Recognizer.VisionOptions } });
const Initial = Schema.Option(RecognizerSettings);

const OpenRequest = Schema.Struct({ source: Schema.Union([Schema.instanceOf<abstract new () => Uint8Array>(Uint8Array).pipe(Transferable.schema(Array.empty)), Schema.instanceOf(Blob).pipe(Transferable.schema(Array.empty)), Schema.String]), password: Schema.optional(Schema.String) });

class DocumentKey extends Data.Class<{ readonly id: string; readonly opening: Option.Option<typeof OpenRequest.Type> }> implements Equal.Equal {
    [Equal.symbol](that: Equal.Equal): boolean {
        return that instanceof DocumentKey && that.id === this.id;
    }
    [Hash.symbol](): number {
        return Hash.string(this.id);
    }
}

const Rpcs = RpcGroup.make(
    Rpc.make('Open', { payload: OpenRequest, success: Schema.Struct({ ...Id, pages: Schema.Natural }), error: PdfError }),
    Rpc.make('Close', { payload: Id }),
    Rpc.make('Render', { payload: { ...Id, page: Schema.Natural, options: Raster.Options }, success: Raster, error: PdfError }),
    Rpc.make('Encode', { payload: { ...Id, page: Schema.Natural, options: Raster.Options, format: Raster.Format }, success: Bytes, error: PdfError }),
    Rpc.make('Extract', { payload: { ...Id, page: Schema.Natural, options: Schema.optional(TextLayout.Options) }, success: TextLayout, error: PdfError }),
    Rpc.make('Inspect', { payload: { ...Id, page: Schema.Natural }, success: PageInventory, error: PdfError }),
    Rpc.make('Search', { payload: { ...Id, query: Schema.Union([Schema.String, Schema.RegExp]), options: Schema.optional(TextLayout.SearchOptions) }, success: Schema.Struct({ page: Schema.Natural, quads: Schema.NonEmptyArray(Quad) }), error: PdfError, stream: true }),
    Rpc.make('MakeSearchable', {
        payload: { ...Id, options: Schema.Struct({ ...Struct.omit(Raster.Options.fields, ['transparent']), languages: Schema.Array(TextLayout.Options.fields.locale.schema), pages: Schema.Natural.pipe(Schema.Array, Schema.optionalKey) }) },
        success: Schema.Struct({ page: Schema.Natural, wordCount: Schema.Natural }),
        error: PdfError,
        stream: true,
    }),
    Rpc.make('Save', { payload: { ...Id, options: Schema.optional(PdfDocument.SaveOptions) }, success: Bytes, error: PdfError }),
);

const make = Effect.fnUntraced(function* (poolOptions: Omit<Parameters<typeof Pool.make>[0], 'acquire'> | Omit<Parameters<typeof Pool.makeWithTTL>[0], 'acquire'>, recognizer?: typeof RecognizerSettings.Type) {
    const initial = yield* RpcWorker.makeInitialMessage(Initial, Effect.succeed(Option.fromUndefinedOr(recognizer)));
    const acquire = RpcClient.make(Rpcs).pipe(Effect.provideServiceEffect(RpcClient.Protocol, RpcClient.makeProtocolWorker({ size: 1, concurrency: Number.Number.POSITIVE_INFINITY })), Effect.provideService(RpcWorker.InitialMessage, Effect.succeed(initial)), terminateWorkers);
    const pool = yield* 'timeToLive' in poolOptions ? Pool.makeWithTTL({ ...poolOptions, acquire }) : Pool.make({ ...poolOptions, acquire });
    const scope = yield* Effect.scope;
    return {
        open: Effect.fn('DocumentWorker.open')(
            function* (source: (typeof OpenRequest.Type)['source'], password?: string) {
                const client = yield* Pool.get(pool);
                const { id, pages } = yield* Effect.acquireRelease(client.Open({ source, password }), ({ id: opened }) => client.Close({ id: opened }).pipe(Effect.ignore, Effect.forkIn(scope, { startImmediately: true })));
                return {
                    pages,
                    render: (index: number, options: typeof Raster.Options.Type): Effect.Effect<Raster, WorkerFailure> => client.Render({ id, page: index, options }),
                    encode: (index: number, options: typeof Raster.Options.Type, format: typeof Raster.Format.Type) => client.Encode({ id, page: index, options, format }),
                    extract: (index: number, options?: typeof TextLayout.Options.Type): Effect.Effect<TextLayout, WorkerFailure> => client.Extract({ id, page: index, options }),
                    inspect: (index: number): Effect.Effect<PageInventory, WorkerFailure> => client.Inspect({ id, page: index }),
                    search: (query: string | RegExp, options?: typeof TextLayout.SearchOptions.Type) => client.Search({ id, query, options }),
                    makeSearchable: (options: Parameters<typeof Recognition.makeSearchable>[1]) => client.MakeSearchable({ id, options }),
                    save: (options?: typeof PdfDocument.SaveOptions.Type) => client.Save({ id, options }),
                } as const;
            },
            (handle) => Effect.flatMap(Effect.acquireRelease(Scope.fork(scope), Scope.close), (held) => Scope.provide(handle, held).pipe(Effect.onExitIf(Exit.isFailure, (exit) => Scope.close(held, exit)))),
        ),
    } as const;
});

class DocumentWorker extends Context.Service<DocumentWorker>()('@rasm/pdf/worker/document/DocumentWorker', { make }) {
    static readonly spawn = () => new Worker(new URL('./runner.worker.js', import.meta.url), { type: 'module' });

    static readonly serve = (runtime: {
        readonly runner: Layer.Layer<WorkerRunner.WorkerRunnerPlatform>;
        readonly openBlob?: Opener<Blob>;
        readonly openPath?: Opener<string>;
        readonly paddleLayer: (settings: typeof RecognizerSettings.cases.Paddle.Type) => Layer.Layer<Recognizer, PdfError>;
        readonly visionLayer?: (options: typeof Recognizer.VisionOptions.Type) => Layer.Layer<Recognizer, PdfError>;
    }) =>
        RpcServer.layer(Rpcs, { disableFatalDefects: true }).pipe(
            Layer.provide(
                Rpcs.toLayer(
                    Effect.gen(function* () {
                        const recognizer = yield* Initial.pipe(RpcWorker.initialMessage, Effect.orDie);
                        const recognizerRef = yield* RcRef.make({
                            acquire: Effect.fromOption(recognizer, () => PdfError.of({ _tag: 'Missing' }, 'recognizer')).pipe(
                                Effect.flatMap((chosen) =>
                                    Match.valueTags(chosen, { Paddle: (settings) => Layer.build(runtime.paddleLayer(settings)), Vision: ({ options }) => (runtime.visionLayer === undefined ? Effect.fail(PdfError.of({ _tag: 'Unsupported', engine: 'vision' }, 'recognizer')) : Layer.build(runtime.visionLayer(options))) }),
                                ),
                                Effect.map(Context.get(Recognizer)),
                            ),
                            idleTimeToLive: Duration.infinity,
                        });
                        const documents = yield* RcMap.make({
                            lookup: Effect.fnUntraced(function* ({ id, opening }: DocumentKey) {
                                const { source, password } = yield* Effect.fromOption(opening, () => PdfError.of({ _tag: 'Missing' }, `document ${id}`));
                                const options = password === undefined ? {} : { password };
                                const document = yield* Match.value(source).pipe(
                                    Match.when(Predicate.isUint8Array, (bytes) => PdfDocument.open(bytes, options)),
                                    Match.when(Predicate.isString, (path) => runtime.openPath?.(path, options) ?? Effect.fail(PdfError.of({ _tag: 'Unsupported', engine: 'mupdf' }, 'file path source'))),
                                    Match.orElse((blob) => runtime.openBlob?.(blob, options) ?? Effect.fail(PdfError.of({ _tag: 'Unsupported', engine: 'mupdf' }, 'blob source'))),
                                );
                                return { document, pages: yield* RcMap.make({ lookup: (index: number) => document.page(index, { recorded: true }), idleTimeToLive: Duration.infinity }) };
                            }),
                            idleTimeToLive: Duration.infinity,
                        });
                        const getDocument = (id: string) =>
                            documents.pipe(
                                RcMap.getOption(new DocumentKey({ id, opening: Option.none() })),
                                Effect.flatMap((found) => Effect.fromOption(found, () => PdfError.of({ _tag: 'Missing' }, `document ${id}`))),
                            );
                        const loaded = (id: string, page: number) => Effect.flatMap(getDocument(id), ({ pages }) => RcMap.get(pages, page));
                        return {
                            Open: Effect.fnUntraced(function* (opening) {
                                const id = yield* SecureRandom.SecureRandom.use((random) => random.uuidV7());
                                const key = new DocumentKey({ id, opening: Option.some(opening) });
                                const { document } = yield* RcMap.get(documents, key).pipe(Effect.tapError(() => RcMap.invalidate(documents, key)));
                                return { id, pages: document.indices.length };
                            }, Effect.scoped),
                            Close: ({ id }) => RcMap.invalidate(documents, new DocumentKey({ id, opening: Option.none() })),
                            Render: ({ id, page, options }) => Effect.scoped(Effect.flatMap(loaded(id, page), (source) => Raster.render(source, options))),
                            Encode: ({ id, page, options, format }) => Effect.scoped(Effect.flatMap(loaded(id, page), (source) => Raster.encode(source, options, format))),
                            Extract: ({ id, page, options }) => Effect.scoped(Effect.flatMap(loaded(id, page), (source) => TextLayout.of(source, options))),
                            Inspect: ({ id, page }) => Effect.scoped(Effect.flatMap(loaded(id, page), PageInventory.of)),
                            Search: ({ id, query, options }) => Stream.unwrap(Effect.map(getDocument(id), ({ document }) => TextLayout.search(document, query, options))),
                            MakeSearchable: ({ id, options }) =>
                                Stream.unwrap(
                                    Effect.map(Effect.all([getDocument(id), RcRef.get(recognizerRef)]), ([{ document, pages }, service]) =>
                                        Recognition.makeSearchable(document, options).pipe(
                                            Stream.provideService(Recognizer, service),
                                            Stream.tap(({ page }) => RcMap.invalidate(pages, page)),
                                        ),
                                    ),
                                ),
                            Save: ({ id, options }) => Effect.scoped(Effect.flatMap(getDocument(id), ({ document }) => document.save(options))),
                        };
                    }),
                ).pipe(Layer.provide(SecureRandom.layerWebCrypto)),
            ),
            Layer.provide(RpcServer.layerProtocolWorkerRunner),
            Layer.provide(runtime.runner),
            Layer.launch,
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DocumentWorker };
