import { Quad } from '@rasm/vector/primitives/quad';
import { Array, Cause, Context, Data, Duration, Effect, Equal, Hash, Layer, Match, Number, Option, Pool, Predicate, RcMap, RcRef, Schema, SchemaTransformation, Scope, Stream, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Rpc, RpcClient, type RpcClientError, RpcGroup, RpcServer, RpcWorker } from 'effect/rpc';
import { Transferable, type WorkerError, type WorkerRunner } from 'effect/workers';
import type { PDFDocument } from 'mupdf';
import { Inspection } from '#/content/inspection';
import { Raster } from '#/content/raster';
import { Text } from '#/content/text';
import { Document } from '#/document';
import { PdfError } from '#/errors';
import { Recognizer } from '#/ocr/recognizer';
import { TextLayer } from '#/ocr/text-layer';

// --- [TYPES] ---------------------------------------------------------------------------

type Opener<Source> = (source: Source, password?: string) => Effect.Effect<PDFDocument, PdfError, Scope.Scope>;

type Failed = PdfError | Cause.NoSuchElementError | RpcClientError.RpcClientError;

type Handle = {
    readonly pages: number;
    readonly render: (index: number, options: typeof Raster.Options.Type) => Effect.Effect<typeof Raster.Bitmap.Type, Failed>;
    readonly encode: (index: number, options: typeof Raster.Options.Type, format: typeof Raster.Format.Type) => Effect.Effect<Uint8Array, Failed>;
    readonly extract: (index: number, options?: typeof Text.Options.Type) => Effect.Effect<typeof Text.Layout.Type, Failed>;
    readonly inspect: (index: number) => Effect.Effect<typeof Inspection.Inventory.Type, Failed>;
    readonly search: (query: string | RegExp, options?: Parameters<typeof Text.search>[2]) => Stream.Stream<{ readonly page: number; readonly quads: Array.NonEmptyReadonlyArray<Quad> }, Failed>;
    readonly recognize: (options: Parameters<typeof TextLayer.recognize>[1]) => Stream.Stream<{ readonly page: number; readonly words: number }, Failed>;
    readonly save: (options?: typeof Document.WriteOptions.Type) => Effect.Effect<Uint8Array, Failed>;
};

// --- [MODELS] --------------------------------------------------------------------------

const NoSuchElement = Schema.instanceOf(Cause.NoSuchElementError, {
    expected: 'NoSuchElementError',
    toCodecJson: () => Schema.link<Cause.NoSuchElementError>()(Schema.TaggedStruct('NoSuchElementError', { message: Schema.String }), SchemaTransformation.transform({ decode: ({ message }) => new Cause.NoSuchElementError(message), encode: ({ message }) => ({ _tag: 'NoSuchElementError' as const, message }) })),
});

const Failure = Schema.Union([PdfError, NoSuchElement]);

const Index = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0));

const Id = { id: Schema.String.check(Schema.isUUID(7)) };

const Bytes = Schema.instanceOf<abstract new () => Uint8Array>(Uint8Array).pipe(Transferable.schema(({ buffer }) => (buffer instanceof ArrayBuffer ? [buffer] : [])));

const Model = Schema.Union([Schema.String, Schema.instanceOf(ArrayBuffer).pipe(Transferable.schema(Array.empty))]);

class Settings extends Schema.Opaque<Settings>()(
    Schema.Struct({
        recognizer: Schema.Option(Schema.TaggedUnion({ Paddle: { model: Schema.StructWithRest(Schema.Struct(Struct.Record(['detection', 'recognition', 'charactersDictionary', 'layout'], Model)), [Schema.Record(Schema.String, Model)]) }, Vision: { options: Recognizer.VisionOptions } })),
    }),
) {}

class Opened extends Data.Class<{ readonly id: string; readonly opening: Option.Option<{ readonly source: Uint8Array | Blob | string; readonly password?: string | undefined }> }> implements Equal.Equal {
    [Equal.symbol](that: Equal.Equal): boolean {
        return that instanceof Opened && that.id === this.id;
    }
    [Hash.symbol](): number {
        return Hash.string(this.id);
    }
}

const Rpcs = RpcGroup.make(
    Rpc.make('Open', {
        payload: { source: Schema.Union([Schema.instanceOf<abstract new () => Uint8Array>(Uint8Array).pipe(Transferable.schema(Array.empty)), Schema.instanceOf(Blob).pipe(Transferable.schema(Array.empty)), Schema.String]), password: Schema.optional(Schema.String) },
        success: Schema.Struct({ ...Id, pages: Index }),
        error: PdfError,
    }),
    Rpc.make('Close', { payload: Id }),
    Rpc.make('Render', { payload: { ...Id, index: Index, options: Raster.Options }, success: Raster.Bitmap, error: Failure }),
    Rpc.make('Encode', { payload: { ...Id, index: Index, options: Raster.Options, format: Raster.Format }, success: Bytes, error: Failure }),
    Rpc.make('Extract', { payload: { ...Id, index: Index, options: Schema.optional(Text.Options) }, success: Text.Layout, error: Failure }),
    Rpc.make('Inspect', { payload: { ...Id, index: Index }, success: Inspection.Inventory, error: Failure }),
    Rpc.make('Search', {
        payload: { ...Id, query: Schema.Union([Schema.String, Schema.RegExp]), options: Schema.optional(Schema.Struct({ ...Text.Options.fields, ...Text.Matching.fields, pages: Index.pipe(Schema.Array, Schema.optionalKey) })) },
        success: Schema.Struct({ page: Index, quads: Schema.NonEmptyArray(Quad) }),
        error: Failure,
        stream: true,
    }),
    Rpc.make('Recognize', {
        payload: { ...Id, options: Schema.Struct({ resolution: Raster.Options.fields.resolution, languages: Schema.Array(Text.Options.fields.locale.schema), pages: Index.pipe(Schema.Array, Schema.optionalKey) }) },
        success: Schema.Struct({ page: Index, words: Index }),
        error: Failure,
        stream: true,
    }),
    Rpc.make('Save', { payload: { ...Id, options: Schema.optional(Document.WriteOptions) }, success: Bytes, error: Failure }),
);

// --- [SERVICES] ------------------------------------------------------------------------

class DocumentWorker extends Context.Service<DocumentWorker, { readonly open: (source: Uint8Array | Blob | string, password?: string) => Effect.Effect<Handle, PdfError | RpcClientError.RpcClientError | WorkerError.WorkerError, Scope.Scope> }>()('@rasm/pdf/worker/document-worker/DocumentWorker') {
    // --- [CLIENT]

    static readonly Settings = Settings;
    static readonly spawn = () => new Worker(new URL('@rasm/pdf/worker/runner.worker', import.meta.url), { type: 'module' });

    // --- [RUNNER]

    static readonly serve = (runtime: {
        readonly runner: Layer.Layer<WorkerRunner.WorkerRunnerPlatform>;
        readonly blob?: Opener<Blob>;
        readonly path?: Opener<string>;
        readonly paddle: (settings: { readonly model: Extract<Option.Option.Value<Settings['recognizer']>, { readonly _tag: 'Paddle' }>['model'] }) => Layer.Layer<Recognizer, PdfError>;
        readonly vision?: (options: typeof Recognizer.VisionOptions.Type) => Layer.Layer<Recognizer, PdfError>;
    }) =>
        RpcServer.layer(Rpcs, { disableFatalDefects: true }).pipe(
            Layer.provide(
                Rpcs.toLayer(
                    Effect.gen(function* () {
                        const { recognizer } = yield* Settings.pipe(RpcWorker.initialMessage, Effect.orDie);
                        const recognizers = yield* recognizer.pipe(
                            Option.map((chosen) =>
                                RcRef.make({
                                    acquire: Match.valueTags(chosen, {
                                        Paddle: ({ model }) => runtime.paddle({ model }),
                                        Vision: ({ options }) => runtime.vision?.(options) ?? Effect.fail(PdfError.of({ _tag: 'Unsupported', engine: 'vision' }, 'recognizer')).pipe((effect) => Layer.effect(Recognizer, effect)),
                                    }).pipe(Layer.build, Effect.map(Context.get(Recognizer))),
                                    idleTimeToLive: Duration.infinity,
                                }),
                            ),
                            Effect.transposeOption,
                        );
                        const documents = yield* RcMap.make({
                            lookup: Effect.fnUntraced(function* ({ id, opening }: Opened) {
                                const { source, password } = yield* Effect.fromOption(opening, () => PdfError.of({ _tag: 'Missing' }, `document ${id}`));
                                const document = yield* Match.value(source).pipe(
                                    Match.when(Predicate.isUint8Array, (bytes) => Document.open(bytes, password)),
                                    Match.when(Predicate.isString, (path) => runtime.path?.(path, password) ?? Effect.fail(PdfError.of({ _tag: 'Unsupported', engine: 'mupdf' }, 'file path source'))),
                                    Match.orElse((blob) => runtime.blob?.(blob, password) ?? Effect.fail(PdfError.of({ _tag: 'Unsupported', engine: 'mupdf' }, 'blob source'))),
                                );
                                return { document, lists: yield* RcMap.make({ lookup: (index: number) => Raster.list(document, index), idleTimeToLive: Duration.infinity }) };
                            }),
                            idleTimeToLive: Duration.infinity,
                        });
                        const held = (id: string) =>
                            documents.pipe(
                                RcMap.getOption(new Opened({ id, opening: Option.none() })),
                                Effect.flatMap((found) => Effect.fromOption(found, () => PdfError.of({ _tag: 'Missing' }, `document ${id}`))),
                            );
                        const listed = (id: string, index: number) => Effect.flatMap(held(id), ({ lists }) => RcMap.get(lists, index));
                        return {
                            Open: Effect.fnUntraced(function* ({ source, password }) {
                                const id = yield* SecureRandom.SecureRandom.use((random) => random.uuidV7());
                                const key = new Opened({ id, opening: Option.some({ source, password }) });
                                const { document } = yield* RcMap.get(documents, key).pipe(Effect.tapError(() => RcMap.invalidate(documents, key)));
                                return { id, pages: document.countPages() };
                            }, Effect.scoped),
                            Close: ({ id }) => RcMap.invalidate(documents, new Opened({ id, opening: Option.none() })),
                            Render: ({ id, index, options }) =>
                                listed(id, index).pipe(
                                    Effect.flatMap((list) => Raster.render(list, options)),
                                    Effect.flatMap(Raster.bitmap),
                                    Effect.catchTag('SchemaError', Effect.die),
                                    Effect.scoped,
                                ),
                            Encode: ({ id, index, options, format }) =>
                                listed(id, index).pipe(
                                    Effect.flatMap((list) => Raster.render(list, options)),
                                    Effect.flatMap((pixmap) => Raster.encode(pixmap, format)),
                                    Effect.catchTag('SchemaError', Effect.die),
                                    Effect.scoped,
                                ),
                            Extract: ({ id, index, options }) =>
                                listed(id, index).pipe(
                                    Effect.flatMap((list) => Text.extract(list, options)),
                                    Effect.scoped,
                                ),
                            Inspect: ({ id, index }) =>
                                held(id).pipe(
                                    Effect.flatMap(({ document }) => Inspection.inventory(document, index)),
                                    Effect.scoped,
                                ),
                            Search: ({ id, query, options }) => Stream.unwrap(held(id).pipe(Effect.map(({ document }) => Text.search(document, query, options)))),
                            Recognize: ({ id, options }) =>
                                Option.match(recognizers, {
                                    onNone: () => Stream.fail(PdfError.of({ _tag: 'Missing' }, 'recognizer')),
                                    onSome: (recognizing) =>
                                        Stream.unwrap(
                                            Effect.gen(function* () {
                                                const [{ document }, service] = yield* Effect.all([held(id), RcRef.get(recognizing)]);
                                                return TextLayer.recognize(document, options).pipe(Stream.provideService(Recognizer, service));
                                            }),
                                        ).pipe(Stream.catchTag('SchemaError', Stream.die)),
                                }),
                            Save: ({ id, options }) =>
                                held(id).pipe(
                                    Effect.flatMap(({ document }) => Document.save(document, options)),
                                    Effect.scoped,
                                ),
                        };
                    }),
                ).pipe(Layer.provide(SecureRandom.layerWebCrypto)),
            ),
            Layer.provide(RpcServer.layerProtocolWorkerRunner),
            Layer.provide(runtime.runner),
            Layer.launch,
        );
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const layerClient = (sizing: Omit<Parameters<typeof Pool.make>[0], 'acquire'> | Omit<Parameters<typeof Pool.makeWithTTL>[0], 'acquire'>, settings: Settings) =>
    Layer.effect(
        DocumentWorker,
        Effect.gen(function* () {
            const acquire = RpcClient.make(Rpcs).pipe(Effect.provideServiceEffect(RpcClient.Protocol, RpcClient.makeProtocolWorker({ size: 1, concurrency: Number.Number.POSITIVE_INFINITY })));
            const pool = yield* 'timeToLive' in sizing ? Pool.makeWithTTL({ ...sizing, acquire }) : Pool.make({ ...sizing, acquire });
            const scope = yield* Effect.scope;
            return {
                open: Effect.fn('DocumentWorker.open')(
                    function* (source: Uint8Array | Blob | string, password?: string) {
                        const client = yield* Pool.get(pool);
                        const { id, pages } = yield* Effect.acquireRelease(client.Open({ source, password }), ({ id: opened }) => Effect.ignore(client.Close({ id: opened })));
                        return {
                            pages,
                            render: (index, options) => client.Render({ id, index, options }),
                            encode: (index, options, format) => client.Encode({ id, index, options, format }),
                            extract: (index, options) => client.Extract({ id, index, options }),
                            inspect: (index) => client.Inspect({ id, index }),
                            search: (query, options) => client.Search({ id, query, options }),
                            recognize: (options) => client.Recognize({ id, options }),
                            save: (options) => client.Save({ id, options }),
                        } satisfies Handle;
                    },
                    (handle) => Effect.flatMap(Effect.acquireRelease(Scope.fork(scope), Scope.close), (held) => Scope.provide(handle, held)),
                ),
            };
        }),
    ).pipe(Layer.provide(RpcWorker.layerInitialMessage(Settings, Effect.succeed(settings))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { DocumentWorker, layerClient };
