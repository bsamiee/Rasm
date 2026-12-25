import { PdfError } from '@rasm/pdf/errors';
import { WebMediaError } from '@rasm/web-media/errors';
import { IngestWorker } from '@rasm/web-media/ingest/worker';
import { Array, ByteSize, Effect, Layer, Match, Schema, Stream, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { FetchHttpClient } from 'effect/http';
import { HttpApiClient } from 'effect/http-api';
import { AtomRegistry } from 'effect/reactivity';
import { Command } from 'effect/ui';
import { EditorState } from '#/editor/state';
import { Api } from '#/model/api';
import { Asset } from '#/model/asset';
import { Placement } from '#/model/placement';
import { Portfolio } from '#/model/portfolio';

// --- [TYPES] ---------------------------------------------------------------------------

const assetCodec: Schema.Codec<typeof Asset.Type> = Schema.toType(Asset);
const compositionsCodec: Schema.Codec<readonly (typeof Portfolio.Composition)['Type'][]> = Portfolio.Composition.pipe(Schema.toType, Schema.Array);

const Event = Schema.Union([EditorState.UploadStatus.cases.Uploading, EditorState.UploadStatus.cases.Saving, Schema.TaggedStruct('Completed', { asset: assetCodec, compositions: compositionsCodec }), Schema.TaggedStruct('Failed', { message: Schema.String })]).pipe(Schema.toTaggedUnion('_tag'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const unreadableMessage = Match.type<string>().pipe(
    Match.when(Match.is(...Asset.cases.pdf.fields.mime.literals), () => 'Browser cannot read PDF. Remove it and add new export'),
    Match.when(Match.is(...Asset.cases.video.fields.mime.literals), () => 'Browser cannot play video. Remove it and add H.264 MP4 or VP9 WebM export'),
    Match.orElse(() => 'Browser cannot read or resize image. Remove it and add new export'),
);

class UploadFile extends Command.Service<UploadFile>()('Editor.UploadFile', { args: Struct.pick(EditorState.UploadItem.fields, ['id', 'file', 'destination']), success: Event, stream: true }) {
    static readonly Event = Event;

    static readonly layer: Layer.Layer<UploadFile> = this.toLayer(
        IngestWorker.useSync(
            (worker) =>
                ({ id: assetId, file, destination }) =>
                    Stream.unwrap(
                        Effect.gen(function* () {
                            const unavailable = WebMediaError.from({ _tag: 'Unavailable' }, file.name);
                            const [{ inspectFile }, { uploadObject }] = yield* Effect.all([Effect.tryPromise({ try: () => import('#/editor/uploads/inspect-file'), catch: unavailable }), Effect.tryPromise({ try: () => import('@rasm/object-storage/upload-object'), catch: unavailable })], { concurrency: 'unbounded' });
                            const [random, api] = yield* Effect.all([SecureRandom.SecureRandom, HttpApiClient.make(Api)]);
                            const { asset, original, renditions } = yield* inspectFile(file, assetId);
                            const { attempt, objects } = yield* api.assets.begin({ payload: asset });
                            const params = { id: asset.id, attempt };
                            const sign = (payload: Parameters<typeof api.assets.sign>[0]['payload']) => api.assets.sign({ params, payload });
                            yield* Effect.forEach(Array.zip(objects, renditions), ([{ key }, rendition]) => Stream.runDrain(uploadObject({ key, file: rendition, sign })), { concurrency: 'unbounded', discard: true });
                            const compositions = yield* Effect.forEach(destination._tag === 'Entry' && !Asset.guards.pdf(asset) ? Placement.fromAsset(asset) : [], (placement) => Effect.map(random.uuidV7(), (id) => Portfolio.Composition.make({ id: Portfolio.Composition.fields.id.make(id), items: [placement] })));
                            const completed = Event.cases.Completed.make({ asset, compositions });
                            const sent = uploadObject({ key: attempt, file: original, sign, concurrency: 3 }).pipe(
                                Stream.map(({ uploaded }) => Event.cases.Uploading.make({ asset: asset.id, uploaded, total: ByteSize.bytes(original.size) })),
                                Stream.concat(Stream.make(Event.cases.Saving.make({ asset: asset.id }))),
                                Stream.concat(Stream.fromEffect(api.assets.complete({ params }).pipe(Effect.as(completed)))),
                            );
                            return Array.isReadonlyArrayEmpty(objects) ? Stream.make(completed) : sent;
                        }),
                    ).pipe(
                        Stream.catch((error) =>
                            Stream.make(
                                Event.cases.Failed.make({
                                    message: Match.valueTags(error, {
                                        WebMediaError: ({ reason }) => ({ Unsupported: 'Browser cannot encode image. Add it in another browser', Unreadable: unreadableMessage(file.type), Unavailable: 'Browser cannot read file. Retry or add it again' })[reason._tag],
                                        PdfError: ({ reason }) => (PdfError.fields.reason.isAnyOf(['PasswordRequired', 'PasswordRejected'])(reason) ? 'PDF is password protected. Remove it and add unlocked export' : unreadableMessage(file.type)),
                                        SchemaError: ({ message }) => `${message}. Remove it and add new export`,
                                        UploadRefused: ({ reason }) => ({ Unknown: 'Upload was discarded in another tab. Retry', Missing: 'Storage did not receive whole file. Retry', Mismatch: 'Storage received another file. Retry' })[reason],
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
                        Stream.provideService(IngestWorker, worker),
                        Stream.provide(Layer.mergeAll(SecureRandom.layerWebCrypto, AtomRegistry.layer, FetchHttpClient.layer)),
                    ),
        ),
    ).pipe(Layer.provide(IngestWorker.layer()));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { UploadFile };
