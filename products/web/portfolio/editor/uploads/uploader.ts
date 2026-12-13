import { PdfError } from '@rasm/pdf/errors';
import { MediaError } from '@rasm/web-media/errors';
import { MetadataEngine } from '@rasm/web-media/ingest/file-metadata';
import { Array, ByteSize, Effect, Layer, Match, Schema, Stream, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { FetchHttpClient } from 'effect/http';
import { HttpApiClient } from 'effect/http-api';
import { AtomRegistry } from 'effect/reactivity';
import { Command } from 'effect/ui';
import { EditorState } from '#/editor/state';
import { Api, type UploadRefusedError } from '#/model/api';
import { Asset } from '#/model/asset';
import { Placement } from '#/model/placement';
import { Portfolio } from '#/model/portfolio';

// --- [MODELS] --------------------------------------------------------------------------

const assetCodec: Schema.Codec<typeof Asset.Type> = Schema.toType(Asset);
const compositionsCodec: Schema.Codec<readonly (typeof Portfolio.Composition.Type)[]> = Portfolio.Composition.pipe(Schema.toType, Schema.Array);

const Event = Schema.Union([EditorState.UploadStatus.cases.Uploading, EditorState.UploadStatus.cases.Saving, Schema.TaggedStruct('Completed', { asset: assetCodec, compositions: compositionsCodec }), Schema.TaggedStruct('Failed', { message: Schema.String })]).pipe(Schema.toTaggedUnion('_tag'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const unreadableMessage = Match.type<string>().pipe(
    Match.when(Match.is(...Asset.cases.pdf.fields.mime.literals), () => 'Browser cannot read PDF. Remove it and add new export'),
    Match.when(Match.is(...Asset.cases.video.fields.mime.literals), () => 'Browser cannot play video. Remove it and add H.264 MP4 or VP9 WebM export'),
    Match.orElse(() => 'Browser cannot read or resize image. Remove it and add new export'),
);

const UploadFile: Command.Factory<Pick<typeof EditorState.UploadItem.Type, 'file' | 'destination'>, typeof Event.Type, true> = Command.make('Editor.UploadFile', { args: Struct.pick(EditorState.UploadItem.fields, ['file', 'destination']), stream: true }, ({ file, destination }) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const unavailable = MediaError.from({ _tag: 'Unavailable' }, file.name);
            const [{ inspectFile }, { uploadObject }] = yield* Effect.all([Effect.tryPromise({ try: () => import('#/editor/uploads/inspect-file'), catch: unavailable }), Effect.tryPromise({ try: () => import('@rasm/object-storage/upload-object'), catch: unavailable })], { concurrency: 'unbounded' });
            const [random, api] = yield* Effect.all([SecureRandom.SecureRandom, HttpApiClient.make(Api)]);
            const sign = (payload: Parameters<typeof api.assets.sign>[0]['payload']) => api.assets.sign({ payload });
            const { asset, original, renditions } = yield* inspectFile(file, yield* random.uuidV7());
            const { attempt, objects } = yield* api.assets.begin({ payload: asset });
            yield* Effect.forEach(Array.zip(objects, renditions), ([{ key }, rendition]) => Stream.runDrain(uploadObject({ key, file: rendition, sign })), { concurrency: 'unbounded', discard: true });
            const located = yield* decodeAsset(Api.locate(asset)).pipe(Effect.orDie);
            const compositions = yield* Effect.forEach(destination._tag === 'Entry' && !Asset.guards.pdf(located) ? Placement.fromAsset(located) : [], (placement) => Effect.map(random.uuidV7(), (id) => Portfolio.Composition.make({ id: Portfolio.Composition.fields.id.make(id), items: [placement] })));
            return uploadObject({ key: attempt, file: original, sign, concurrency: 3 }).pipe(
                Stream.map(({ uploaded }) => Event.cases.Uploading.make({ asset: asset.id, uploaded, total: ByteSize.bytes(original.size) })),
                Stream.concat(Stream.make(Event.cases.Saving.make({ asset: asset.id }))),
                Stream.concat(Stream.fromEffect(api.assets.complete({ params: { id: asset.id, attempt } }).pipe(Effect.as(Event.cases.Completed.make({ asset: located, compositions }))))),
            );
        }),
    ).pipe(
        Stream.catch((error) =>
            Stream.make(
                Event.cases.Failed.make({
                    message: Match.valueTags(error, {
                        MediaError: ({ reason }) =>
                            ({
                                Unsupported: 'Browser cannot encode image. Add it in another browser',
                                Unreadable: unreadableMessage(file.type),
                                Unavailable: 'Browser cannot read file. Retry or add it again',
                            })[reason._tag],
                        PdfError: ({ reason }) => (PdfError.fields.reason.isAnyOf(['PasswordRequired', 'PasswordRejected'])(reason) ? 'PDF is password protected. Remove it and add unlocked export' : unreadableMessage(file.type)),
                        SchemaError: ({ message }) => `${message}. Remove it and add new export`,
                        UploadRefusedError: ({ message }: UploadRefusedError) => message,
                        HttpClientError: () => 'Upload could not reach storage. Retry',
                        ObjectStorageError: () => 'Storage did not confirm upload. Retry',
                        Conflict: () => 'File already uploaded with other details. Remove it and add it again',
                        Unauthorized: () => 'Session ended. Sign in again and retry',
                        Forbidden: () => 'Session ended. Sign in again and retry',
                        ServiceUnavailable: () => 'Server could not record upload. Retry',
                    }),
                }),
            ),
        ),
        Stream.provide(Layer.mergeAll(SecureRandom.layerWebCrypto, AtomRegistry.layer, Layer.effect(MetadataEngine, MetadataEngine.make(new URL(import.meta.env.BASE_URL, location.href))).pipe(Layer.provideMerge(FetchHttpClient.layer)))),
    ),
);

const decodeAsset = Schema.decodeEffect(Asset);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Uploader = { Event, UploadFile } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Uploader };
