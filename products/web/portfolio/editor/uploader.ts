import { MediaError } from '@rasm/media/error';
import { Uploader as MediaUploader } from '@rasm/media/uploader';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Array, type Cause, Effect, Match, Queue, Schema, Stream } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { FetchHttpClient, HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { HttpApiClient } from 'effect/http-api';
import { AtomRegistry } from 'effect/reactivity';
import { Command } from 'effect/ui';
import { EditorState } from '#/editor/state';
import { Api, type UploadRefused } from '#/model/api';
import { Asset, AssetId, PdfAsset, VideoAsset } from '#/model/asset';
import { Composition, Placement } from '#/model/placement';

// --- [CONSTANTS] -----------------------------------------------------------------------

const refused = {
    UploadRefused: ({ message }: UploadRefused) => message,
    HttpClientError: () => 'Upload could not reach storage. Retry',
    Conflict: () => 'File already uploaded with other details. Remove it and add it again',
    Unauthorized: () => 'Session ended. Sign in again and retry',
    Forbidden: () => 'Session ended. Sign in again and retry',
    ServiceUnavailable: () => 'Server could not record upload. Retry',
} as const;

const stagedFiles = new Map<string, File>();

// --- [MODELS] --------------------------------------------------------------------------

const UploadEvent = Schema.TaggedUnion({
    Reading: { id: Schema.String },
    Prepared: { id: Schema.String, assetId: AssetId, compositionIds: Schema.Array(Composition.fields.id) },
    Progress: { id: Schema.String, uploaded: Schema.Finite, total: Schema.Finite },
    Saving: { id: Schema.String },
    Completed: { id: Schema.String, asset: Asset, compositions: Composition.pipe(Schema.toType, Schema.Array) },
    Failed: { id: Schema.String, message: Schema.String },
});

class UploadArgs extends Schema.Opaque<UploadArgs>()(
    Schema.Struct({
        id: Schema.String,
        destination: EditorState.UploadDestination,
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const stash = (id: string, file: File): void => {
    stagedFiles.set(id, file);
};

const drop = (id: string): void => {
    stagedFiles.delete(id);
};

const clear = (ids: readonly string[]): void => {
    for (const id of ids) {
        stagedFiles.delete(id);
    }
};

const unreadableMessage = Match.type<string>().pipe(
    Match.when(Match.is(...PdfAsset.fields.mime.literals), () => 'Browser cannot read PDF. Remove it and add new export'),
    Match.when(Match.is(...VideoAsset.fields.mime.literals), () => 'Browser cannot play video. Remove it and add H.264 MP4 or VP9 WebM export'),
    Match.orElse(() => 'Browser cannot read or resize image. Remove it and add new export'),
);

const describeMediaError = (type: string) =>
    Match.type<MediaError['reason']>().pipe(
        Match.tagsExhaustive({
            Protected: () => 'PDF is password protected. Remove it and add unlocked export',
            Unsupported: () => 'Browser cannot encode image. Add it in another browser',
            Unreadable: () => unreadableMessage(type),
            Missing: () => unreadableMessage(type),
            Unavailable: () => 'Browser cannot read file. Retry or add it again',
        }),
    );

const runUpload = ({ id, destination }: UploadArgs): Stream.Stream<typeof UploadEvent.Type> =>
    Stream.unwrap(
        Effect.gen(function* () {
            const events = yield* Effect.acquireRelease(Queue.make<typeof UploadEvent.Type, Cause.Done>(), Queue.shutdown);
            const file = stagedFiles.get(id);
            if (file === undefined) {
                Queue.offerUnsafe(events, { _tag: 'Failed', id, message: 'File is no longer available. Remove it and add it again' });
                Queue.endUnsafe(events);
                return Stream.fromQueue(events);
            }
            const task = Effect.gen(function* () {
                Queue.offerUnsafe(events, { _tag: 'Reading', id });
                const { inspectFile } = yield* Effect.tryPromise({ try: () => import('#/editor/inspect-file'), catch: MediaError.of('Unavailable', file.name) });
                const [random, api, http] = yield* Effect.all([SecureRandom.SecureRandom, HttpApiClient.make(Api), HttpClient.HttpClient]);
                const { asset, renditions } = yield* inspectFile(file, yield* random.uuidV7());
                const { attempt, objects } = yield* api.assets.begin({ payload: asset });
                yield* Effect.forEach(
                    Array.zip(objects, renditions),
                    Effect.fnUntraced(function* ([{ key }, rendition]: readonly [{ readonly key: string }, File]) {
                        const { url, headers } = yield* api.assets.sign({ payload: ObjectStorage.UploadRequest.cases.PutObject.make({ key }) });
                        const body = yield* Effect.tryPromise({ try: () => rendition.bytes(), catch: MediaError.of('Unreadable', `${file.name} rendition ${rendition.name}`) });
                        yield* Effect.flatMap(http.execute(HttpClientRequest.put(url, { headers }).pipe(HttpClientRequest.bodyUint8Array(body, rendition.type))), HttpClientResponse.filterStatusOk).pipe(Effect.provideService(HttpClient.TracerPropagationEnabled, false));
                    }),
                    { concurrency: 'unbounded', discard: true },
                );
                const placements = destination._tag === 'Entry' && !Asset.guards.pdf(asset) ? Placement.fromAsset(asset) : [];
                const ids = yield* Effect.forEach(placements, () => random.uuidV7());
                const compositions = Array.zipWith(ids, placements, (compositionId, placement) => Composition.make({ id: Composition.fields.id.make(compositionId), items: [placement] }));
                Queue.offerUnsafe(events, { _tag: 'Prepared', id, assetId: asset.id, compositionIds: compositions.map((item) => item.id) });
                yield* MediaUploader.upload({
                    key: attempt,
                    file,
                    contentType: file.type,
                    sign: (request) => api.assets.sign({ payload: request }),
                    onProgress: ({ uploaded, total }) => {
                        Queue.offerUnsafe(events, { _tag: 'Progress', id, uploaded, total });
                    },
                });
                Queue.offerUnsafe(events, { _tag: 'Saving', id });
                yield* api.assets.complete({ params: { id: asset.id, attempt } });
                stagedFiles.delete(id);
                Queue.offerUnsafe(events, { _tag: 'Completed', id, asset, compositions });
            }).pipe(
                Effect.catch((error) =>
                    Effect.sync(() => {
                        const message = Match.valueTags(error, {
                            MediaError: ({ reason }) => describeMediaError(file.type)(reason),
                            SchemaError: ({ message: text }) => `${text}. Remove it and add new export`,
                            ...refused,
                        });
                        Queue.offerUnsafe(events, { _tag: 'Failed', id, message });
                    }),
                ),
                Effect.ensuring(Effect.sync(() => Queue.endUnsafe(events))),
                Effect.provide([SecureRandom.layerWebCrypto, FetchHttpClient.layer, AtomRegistry.layer]),
            );
            yield* Effect.forkScoped(task);
            return Stream.fromQueue(events);
        }),
    );

const UploadFile = Command.make(
    'Editor.UploadFile',
    {
        args: { id: Schema.String, destination: EditorState.UploadDestination },
        stream: true,
    },
    runUpload,
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Uploader = { Event: UploadEvent, UploadFile, stash, drop, clear } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Uploader };
