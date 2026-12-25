import { WebMediaError } from '@rasm/web-media/errors';
import { IngestWorker } from '@rasm/web-media/ingest/worker';
import { Array, ByteSize, Effect, Layer, Match, Number, Record, Schedule, Schema, Semaphore, Stream, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { FetchHttpClient, HttpClient, HttpClientError } from 'effect/http';
import { HttpApiClient } from 'effect/http-api';
import { AtomRegistry } from 'effect/reactivity';
import { Command } from 'effect/ui';
import { EditorState } from '#/editor/state';
import { Api } from '#/model/api';
import { Asset } from '#/model/asset';
import { Placement } from '#/model/placement';
import { Portfolio } from '#/model/portfolio';

// --- [TYPES] ---------------------------------------------------------------------------

const compositionsCodec: Schema.Codec<readonly (typeof Portfolio.Composition)['Type'][]> = Portfolio.Composition.pipe(Schema.toType, Schema.Array);

const Event = Schema.Union([
    EditorState.UploadStatus.cases.Converting,
    EditorState.UploadStatus.cases.Reading,
    EditorState.UploadStatus.cases.Uploading,
    EditorState.UploadStatus.cases.Saving,
    Schema.TaggedStruct('Completed', { asset: EditorState.Inspection.cases.Inspected.fields.asset, compositions: compositionsCodec }),
    Schema.TaggedStruct('Failed', { message: Schema.String }),
]).pipe(Schema.toTaggedUnion('_tag'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isConvertible = Schema.is(Asset.ConvertedType);

const unreadableMessage = Match.type<Pick<File, 'name' | 'type'>>().pipe(
    Match.when({ type: Match.is(...Asset.cases.pdf.fields.mime.literals) }, () => 'Browser cannot read PDF. Remove it and add new export'),
    Match.when({ type: Match.is(...Asset.cases.video.fields.mime.literals, ...Asset.ConvertedType.literals) }, ({ name }) => `Browser cannot play ${name}. Remove it and add H.264 MP4 or VP9 WebM export`),
    Match.orElse(() => 'Browser cannot read or resize image. Remove it and add new export'),
);

const isGone = <E extends { readonly _tag: string }>(error: E | HttpClientError.HttpClientError): error is HttpClientError.HttpClientError => HttpClientError.isHttpClientError(error) && error.response?.status === 404;

class UploadFile extends Command.Service<UploadFile>()('Editor.UploadFile', { args: Struct.pick(EditorState.UploadItem.fields, ['id', 'file', 'destination']), success: Event, stream: true }) {
    static readonly Event = Event;

    static readonly layer: Layer.Layer<UploadFile> = this.toLayer(
        Effect.map(
            Effect.all([IngestWorker, Semaphore.make(2), Effect.sync(() => new WeakMap<File, typeof EditorState.Inspection.cases.Inspected.Type>())]),
            ([worker, slots, inspections]) =>
                ({ id: assetId, file, destination }) =>
                    Stream.unwrap(
                        Effect.gen(function* () {
                            yield* slots.takeScoped(1);
                            const unavailable = WebMediaError.from({ _tag: 'Unavailable' }, file.name);
                            const upload = Effect.fnUntraced(function* ({ asset, files }: typeof EditorState.Inspection.cases.Inspected.Type) {
                                const { uploadObject } = yield* Effect.tryPromise({ try: () => import('@rasm/object-storage/upload-object'), catch: unavailable });
                                const [random, api] = yield* Effect.all([SecureRandom.SecureRandom, HttpApiClient.make(Api, { transformClient: HttpClient.retryTransient({ schedule: Schedule.exponential('250 millis').pipe(Schedule.jittered, Schedule.upTo({ times: 3 })) }) })]);
                                const { attempt, objects } = yield* api.assets.begin({ payload: asset });
                                const params = { id: asset.id, attempt };
                                const compositions = yield* Effect.forEach(destination._tag === 'Entry' && !Asset.guards.pdf(asset) ? Placement.fromAsset(asset) : [], (placement) => Effect.map(random.uuidV7(), (id) => Portfolio.Composition.make({ id: Portfolio.Composition.fields.id.make(id), items: [placement] })));
                                const missing = objects.flatMap((object) => Array.fromNullishOr(files.get(Asset.href(asset, object.width, object.sheet))).map((blob) => ({ ...object, blob })));
                                const total = ByteSize.bytes(Number.sumAll(missing.map(({ blob }) => blob.size)));
                                return Stream.fromIterable(missing).pipe(
                                    Stream.flatMap(
                                        ({ key, uploadId, blob }) => {
                                            const send = (resume?: string) => uploadObject({ key, file: blob, sign: (payload) => api.assets.sign({ params, payload }), concurrency: 3, resume, abortOnError: false });
                                            const sent = uploadId === undefined ? send() : Stream.catchIf(send(uploadId), isGone, () => send());
                                            return Stream.map(sent, ({ uploaded }) => ({ key, uploaded }));
                                        },
                                        { concurrency: 6 },
                                    ),
                                    Stream.mapAccum(Record.empty<string, ByteSize.ByteSize>, (arrived, { key, uploaded }) => {
                                        const next = Record.set(arrived, key, uploaded);
                                        return [next, [Event.cases.Uploading.make({ uploaded: ByteSize.ReducerSum.combineAll(Record.values(next)), total })]] as const;
                                    }),
                                    Stream.concat(Stream.make(Event.cases.Saving.make({}))),
                                    Stream.concat(Stream.fromEffect(api.assets.complete({ params }).pipe(Effect.as(Event.cases.Completed.make({ asset, compositions }))))),
                                );
                            });
                            const inspected = inspections.get(file);
                            return inspected === undefined
                                ? Effect.tryPromise({ try: () => import('#/editor/uploads/inspect-file'), catch: unavailable }).pipe(
                                      Effect.map((module) => module.inspectFile(file, assetId)),
                                      Stream.unwrap,
                                      Stream.flatMap(
                                          EditorState.Inspection.matchOrElse(
                                              {
                                                  Inspected: (inspection) => {
                                                      inspections.set(file, inspection);
                                                      return Stream.unwrap(upload(inspection));
                                                  },
                                              },
                                              (status) => Stream.make(status),
                                          ),
                                      ),
                                  )
                                : Stream.unwrap(upload(inspected));
                        }),
                    ).pipe(
                        Stream.catch((error) =>
                            Stream.make(
                                Event.cases.Failed.make({
                                    message: Match.valueTags(error, {
                                        WebMediaError: ({ reason }) =>
                                            ({
                                                Unsupported: isConvertible(file.type) ? unreadableMessage(file) : 'Browser cannot encode image. Add it in another browser',
                                                Unreadable: unreadableMessage(file),
                                                Unavailable: 'Browser cannot read file. Retry or add it again',
                                                Missing: 'Browser cannot read file. Retry or add it again',
                                                PasswordRequired: 'PDF is password protected. Remove it and add unlocked export',
                                                PasswordRejected: 'PDF is password protected. Remove it and add unlocked export',
                                            })[reason._tag],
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
