import { MediaError } from '@rasm/media/errors';
import { uploadObject } from '@rasm/object-storage/upload';
import { PdfError } from '@rasm/pdf/errors';
import { Array, Effect, Layer, Match, Schema, Stream, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { FetchHttpClient } from 'effect/http';
import { HttpApiClient } from 'effect/http-api';
import { AtomRegistry } from 'effect/reactivity';
import { Command } from 'effect/ui';
import { EditorState } from '#/editor/state';
import { Api } from '#/model/api';
import { Asset, AssetId, PdfAsset, VideoAsset } from '#/model/asset';
import { Composition, Placement } from '#/model/placement';

// --- [CONSTANTS] -----------------------------------------------------------------------

const stagedFiles = new Map<string, File>();

// --- [MODELS] --------------------------------------------------------------------------

const Event = Schema.TaggedUnion({
    Reading: { id: Schema.String },
    Prepared: { id: Schema.String, assetId: AssetId, compositionIds: Schema.Array(Composition.fields.id) },
    Progress: { id: Schema.String, uploaded: Schema.Finite, total: Schema.Finite },
    Saving: { id: Schema.String },
    Completed: { id: Schema.String, asset: Asset, compositions: Composition.pipe(Schema.toType, Schema.Array) },
    Failed: { id: Schema.String, message: Schema.String },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const stash = (id: string, file: File): void => {
    stagedFiles.set(id, file);
};

const drop = (id: string): void => {
    stagedFiles.delete(id);
};

const clear = (ids: readonly string[]): void => {
    ids.forEach(drop);
};

const unreadableMessage = Match.type<string>().pipe(
    Match.when(Match.is(...PdfAsset.fields.mime.literals), () => 'Browser cannot read PDF. Remove it and add new export'),
    Match.when(Match.is(...VideoAsset.fields.mime.literals), () => 'Browser cannot play video. Remove it and add H.264 MP4 or VP9 WebM export'),
    Match.orElse(() => 'Browser cannot read or resize image. Remove it and add new export'),
);

const UploadFile = Command.make('Editor.UploadFile', { args: Struct.pick(EditorState.UploadItem.fields, ['id', 'destination']), stream: true }, ({ id, destination }) => {
    const file = stagedFiles.get(id);
    return file === undefined
        ? Stream.make(Event.cases.Failed.make({ id, message: 'File is no longer available. Remove it and add it again' }))
        : Stream.unwrap(
              Effect.gen(function* () {
                  const { inspectFile } = yield* Effect.tryPromise({ try: () => import('#/editor/inspect-file'), catch: MediaError.of({ _tag: 'Unavailable' }, file.name) });
                  const [random, api] = yield* Effect.all([SecureRandom.SecureRandom, HttpApiClient.make(Api)]);
                  const sign = (payload: Parameters<typeof api.assets.sign>[0]['payload']) => api.assets.sign({ payload });
                  const { asset, original, renditions } = yield* inspectFile(file, yield* random.uuidV7());
                  const { attempt, objects } = yield* api.assets.begin({ payload: asset });
                  yield* Effect.forEach(Array.zip(objects, renditions), ([{ key }, rendition]) => Stream.runDrain(uploadObject({ key, file: rendition, sign })), { concurrency: 'unbounded', discard: true });
                  const placements = destination._tag === 'Entry' && !Asset.guards.pdf(asset) ? Placement.fromAsset(asset) : [];
                  const ids = yield* Effect.forEach(placements, () => random.uuidV7());
                  const compositions = Array.zipWith(ids, placements, (compositionId, placement) => Composition.make({ id: Composition.fields.id.make(compositionId), items: [placement] }));
                  return Stream.make(Event.cases.Prepared.make({ id, assetId: asset.id, compositionIds: compositions.map(Struct.get('id')) })).pipe(
                      Stream.concat(uploadObject({ key: attempt, file: original, sign, concurrency: 3 }).pipe(Stream.map((uploaded) => Event.cases.Progress.make({ id, uploaded, total: original.size })))),
                      Stream.concat(Stream.make(Event.cases.Saving.make({ id }))),
                      Stream.concat(Stream.fromEffect(api.assets.complete({ params: { id: asset.id, attempt } }).pipe(Effect.andThen(Effect.sync(() => drop(id))), Effect.as(Event.cases.Completed.make({ id, asset, compositions }))))),
                  );
              }),
          ).pipe(
              Stream.prepend([Event.cases.Reading.make({ id })]),
              Stream.catch((error) =>
                  Stream.make(
                      Event.cases.Failed.make({
                          id,
                          message: Match.valueTags(error, {
                              MediaError: ({ reason }) =>
                                  ({
                                      Unsupported: 'Browser cannot encode image. Add it in another browser',
                                      Unreadable: unreadableMessage(file.type),
                                      Unavailable: 'Browser cannot read file. Retry or add it again',
                                  })[reason._tag],
                              PdfError: ({ reason }) => (PdfError.fields.reason.isAnyOf(['PasswordRequired', 'PasswordRejected'])(reason) ? 'PDF is password protected. Remove it and add unlocked export' : unreadableMessage(file.type)),
                              SchemaError: ({ message }) => `${message}. Remove it and add new export`,
                              UploadRefused: ({ message }) => message,
                              HttpClientError: () => 'Upload could not reach storage. Retry',
                              StorageError: () => 'Storage did not confirm upload. Retry',
                              XmlError: () => 'Storage answered upload in unreadable form. Retry',
                              Conflict: () => 'File already uploaded with other details. Remove it and add it again',
                              Unauthorized: () => 'Session ended. Sign in again and retry',
                              Forbidden: () => 'Session ended. Sign in again and retry',
                              ServiceUnavailable: () => 'Server could not record upload. Retry',
                          }),
                      }),
                  ),
              ),
              Stream.provide(Layer.mergeAll(SecureRandom.layerWebCrypto, FetchHttpClient.layer, AtomRegistry.layer)),
          );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Uploader = { Event, UploadFile, stash, drop, clear } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Uploader };
