import { MediaAsset } from '@rasm/web-media/asset';
import { WebMediaError } from '@rasm/web-media/errors';
import { MediaConversion } from '@rasm/web-media/ingest/media-conversion';
import { IngestWorker } from '@rasm/web-media/ingest/worker';
import { Ladder } from '@rasm/web-media/ladder';
import type { Rendition } from '@rasm/web-media/rendition';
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

const { Converting, Inspected, Reading } = EditorState.Inspection.cases;
const { mime } = Asset.cases.image.fields.renditions.schema.value.fields;
const isPdf = Schema.is(Asset.cases.pdf.fields.mime);
const decodeAsset = Schema.decodeUnknownEffect(Asset);
const encodeMedia = Schema.encodeEffect(MediaAsset);
const isConvertible = Schema.is(Asset.ConvertedType);

const unreadableMessage = Match.type<Pick<File, 'name' | 'type'>>().pipe(
    Match.when({ type: Match.is(...Asset.cases.pdf.fields.mime.literals) }, () => 'Browser cannot read PDF. Remove it and add new export'),
    Match.when({ type: Match.is(...Asset.cases.video.fields.mime.literals, ...Asset.ConvertedType.literals) }, ({ name }) => `Browser cannot play ${name}. Remove it and add H.264 MP4 or VP9 WebM export`),
    Match.orElse(() => 'Browser cannot read or resize image. Remove it and add new export'),
);

const isGone = <E extends { readonly _tag: string }>(error: E | HttpClientError.HttpClientError): error is HttpClientError.HttpClientError => HttpClientError.isHttpClientError(error) && error.response?.status === 404;

const inspectFile = (source: File, id: typeof Asset.Id.Type) => {
    const describe = (pictures: readonly { readonly rendition: Pick<Rendition, 'width' | 'mime'>; readonly blob: Blob }[], sheet?: number) => ({
        renditions: pictures.map(({ rendition, blob }) => ({ width: rendition.width, size: blob.size, mime: rendition.mime })),
        files: pictures.map(({ rendition, blob }) => [Asset.href({ id }, rendition.width, sheet), blob] as const),
    });
    const createInspected = (original: File, media: object, files: ReturnType<typeof describe>['files']) => Effect.map(decodeAsset({ ...media, id, name: original.name, size: original.size }), (asset) => Inspected.make({ asset, files: new Map([...files, [Asset.href(asset), original] as const]) }));
    const inspectPdf = (file: File) =>
        Effect.tryPromise({ try: () => import('@rasm/web-media/view/pdf/pdfjs'), catch: WebMediaError.from({ _tag: 'Unavailable' }, file.name) }).pipe(
            Effect.flatMap(({ Pdfjs }) =>
                Effect.map(Pdfjs.readPages(file, { concurrency: 8 }), (pages) =>
                    Pdfjs.drawPages(file, { size: 1600, ladder: Ladder.make({ widths: { _tag: 'Bytes', minimumWidth: 480, minimumStep: ByteSize.kilobytes(20), maximumCount: 2 }, formats: [{ mime: 'image/jpeg', quality: 0.8 }] }), concurrency: 2 }).pipe(
                        Stream.scan(Array.empty<ReturnType<typeof describe>>, (sheets, pictures) => Array.append(sheets, describe(pictures, sheets.length + 1))),
                        Stream.mapEffect((sheets) =>
                            Match.value(sheets.length).pipe(
                                Match.when(pages.length, () => createInspected(file, { kind: 'pdf', mime: file.type, pages: Array.zipWith(pages, sheets, (page, { renditions }) => ({ ...page, renditions })) }, sheets.flatMap(Struct.get('files')))),
                                Match.orElse(() => Effect.succeed(Converting.make({ progress: sheets.length / pages.length }))),
                            ),
                        ),
                    ),
                ),
            ),
            Stream.unwrap,
        );
    const inspectMedia = (file: File) =>
        IngestWorker.use(({ ingest }) => ingest(file, { ladder: Ladder.make({ widths: { _tag: 'Bytes', minimumWidth: 256, minimumStep: ByteSize.kilobytes(20), maximumCount: 5 }, formats: [{ mime: Schema.is(mime)(file.type) ? file.type : Array.lastNonEmpty(mime.literals) }] }), concurrency: 8 })).pipe(
            Effect.filterOrFail(
                ({ asset }) => !MediaAsset.guards.video(asset) || document.createElement('video').canPlayType(asset.type) !== '',
                () => WebMediaError.of({ _tag: 'Unreadable' }, file.name),
            ),
            Effect.flatMap(({ asset, encoded, file: original }) => {
                const { renditions, files } = describe(encoded);
                return Effect.flatMap(encodeMedia(asset), (media) => createInspected(original, { ...(media.kind === 'image' ? Struct.omit(media, ['renditions']) : media), ...(Array.isReadonlyArrayNonEmpty(renditions) && { renditions }) }, files));
            }),
            Stream.fromEffect,
        );
    const storable = isConvertible(source.type)
        ? Stream.unwrap(IngestWorker.useSync(({ convert }) => Stream.takeUntil(convert(source, MediaConversion.make({ target: MediaConversion.fields.target.cases.File.make({ mime: 'video/mp4' }) })), MediaConversion.Event.guards.Written)))
        : Stream.make(MediaConversion.Event.cases.Written.make({ file: source, isRoot: true }));
    return storable.pipe(
        Stream.flatMap(
            MediaConversion.Event.match({
                Progressed: ({ progress }) => Stream.make(Converting.make({ progress })),
                Written: ({ file }) =>
                    Stream.concat(
                        Stream.make(Reading.make({})),
                        Match.value(file).pipe(
                            Match.when(({ type }: File) => isPdf(type), inspectPdf),
                            Match.orElse(inspectMedia),
                        ),
                    ),
            }),
        ),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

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
                            const upload = Effect.fnUntraced(function* ({ asset, files }: typeof EditorState.Inspection.cases.Inspected.Type) {
                                const { uploadObject } = yield* Effect.tryPromise({ try: () => import('@rasm/object-storage/upload-object'), catch: WebMediaError.from({ _tag: 'Unavailable' }, file.name) });
                                const [random, api] = yield* Effect.all([SecureRandom.SecureRandom, HttpApiClient.make(Api, { transformClient: HttpClient.retryTransient({ schedule: Schedule.exponential('250 millis').pipe(Schedule.jittered, Schedule.upTo({ times: 3 })) }) })]);
                                const { attempt, objects } = yield* api.assets.begin({ payload: asset });
                                const params = { id: asset.id, attempt };
                                const compositions = yield* Effect.forEach(destination._tag === 'Entry' && !Asset.guards.pdf(asset) ? Placement.fromAsset(asset) : [], (placement) => Effect.map(random.uuidV7(), (id) => Portfolio.Composition.make({ id: Portfolio.Composition.fields.id.make(id), items: [placement] })));
                                const missing = objects.flatMap((object) => Array.fromNullishOr(files.get(Asset.href(asset, object.width, object.sheet))).map((blob) => ({ ...object, blob })));
                                const total = ByteSize.bytes(Number.sumAll(missing.map(({ blob }) => blob.size)));
                                return Stream.fromIterable(missing).pipe(
                                    Stream.flatMap(
                                        ({ key, uploadId, blob }) => {
                                            const send = (openUploadId?: string) => uploadObject({ key, file: blob, sign: (payload) => api.assets.sign({ params, payload }), concurrency: 3, uploadId: openUploadId, abortOnError: false });
                                            const progress = uploadId === undefined ? send() : Stream.catchIf(send(uploadId), isGone, () => send());
                                            return Stream.map(progress, ({ uploaded }) => ({ key, uploaded }));
                                        },
                                        { concurrency: 6 },
                                    ),
                                    Stream.mapAccum(Record.empty<string, ByteSize.ByteSize>, (uploadedByKey, { key, uploaded }) => {
                                        const next = Record.set(uploadedByKey, key, uploaded);
                                        return [next, [Event.cases.Uploading.make({ uploaded: ByteSize.ReducerSum.combineAll(Record.values(next)), total })]] as const;
                                    }),
                                    Stream.concat(Stream.make(Event.cases.Saving.make({}))),
                                    Stream.concat(Stream.fromEffect(api.assets.complete({ params }).pipe(Effect.as(Event.cases.Completed.make({ asset, compositions }))))),
                                );
                            });
                            const cachedInspection = inspections.get(file);
                            return cachedInspection === undefined
                                ? inspectFile(file, assetId).pipe(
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
                                : Stream.unwrap(upload(cachedInspection));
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
