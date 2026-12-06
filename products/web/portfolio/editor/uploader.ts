import { MediaError } from '@rasm/media/error';
import { Uploader as MediaUploader } from '@rasm/media/uploader';
import { ObjectStorage } from '@rasm/object-storage/storage';
import AwsS3 from '@uppy/aws-s3';
import Uppy, { type Body, type Meta, type UppyFile } from '@uppy/core';
import { Array, ByteSize, Data, Effect, Equivalence, Function, Layer, Match, Optic, Record, Result, Schema, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { FetchHttpClient, HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { HttpApiClient } from 'effect/http-api';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { assets, draft, hero, PortfolioClient, recoveryRequest, updateEntry } from '#/editor/state';
import { Api, type UploadRefused } from '#/model/api';
import { Asset, PdfAsset, uploadLimit, VideoAsset } from '#/model/asset';
import { Composition, Placement } from '#/model/placement';
import type { Entry } from '#/model/portfolio';

// --- [TYPES] ---------------------------------------------------------------------------

type Destination = Data.TaggedEnum<{ Library: object; Hero: object; Entry: { readonly id: Entry['id'] } }>;
interface UploadMeta extends Meta {
    readonly destination: Destination;
    readonly prepared?: { readonly asset: Composition['items'][number]['asset']; readonly compositions: readonly Composition[]; readonly attempt: string; readonly key: string };
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const refused = {
    UploadRefused: ({ message }: UploadRefused) => message,
    HttpClientError: () => 'Upload could not reach storage. Retry',
    Conflict: () => 'File already uploaded with other details. Remove it and add it again',
    Unauthorized: () => 'Session ended. Sign in again and retry',
    Forbidden: () => 'Session ended. Sign in again and retry',
    ServiceUnavailable: () => 'Server could not record upload. Retry',
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Destination = Data.taggedEnum<Destination>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const hasPendingHero = (queued: Readonly<Record<string, UppyFile<UploadMeta, Body>>>) => Object.values(queued).some((item) => Destination.$is('Hero')(item.meta.destination) && item.progress.uploadComplete !== true);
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
const signed = Effect.fn('signed')(function* (request: unknown) {
    const client = yield* HttpApiClient.make(Api);
    return yield* client.assets.sign({ payload: yield* Schema.decodeUnknownEffect(ObjectStorage.UploadRequest)(request) });
}, Effect.provide(FetchHttpClient.layer));
const uploadRendition = (api: Effect.Success<typeof PortfolioClient>, http: HttpClient.HttpClient, name: string) =>
    Effect.fnUntraced(function* ([{ key }, rendition]: readonly [{ readonly key: string }, File]) {
        const { url, headers } = yield* api.assets.sign({ payload: ObjectStorage.UploadRequest.cases.PutObject.make({ key }) });
        const body = yield* Effect.tryPromise({ try: () => rendition.bytes(), catch: MediaError.of('Unreadable', `${name} rendition ${rendition.name}`) });
        yield* Effect.flatMap(http.execute(HttpClientRequest.put(url, { headers }).pipe(HttpClientRequest.bodyUint8Array(body, rendition.type))), HttpClientResponse.filterStatusOk).pipe(Effect.provideService(HttpClient.TracerPropagationEnabled, false));
    });
const prepare = Effect.fnUntraced(
    function* ({ meta: { destination: target }, name, type }: UppyFile<UploadMeta, Body>, data: Blob) {
        const { inspectFile } = yield* Effect.tryPromise({ try: () => import('#/editor/inspect-file'), catch: MediaError.of('Unavailable', name) });
        const [random, api, http] = yield* Effect.all([SecureRandom.SecureRandom, PortfolioClient, HttpClient.HttpClient]);
        const { asset, renditions } = yield* inspectFile(new File([data], name, { type }), yield* random.uuidV7());
        const { attempt, objects } = yield* api.assets.begin({ payload: asset });
        yield* Effect.forEach(Array.zip(objects, renditions), uploadRendition(api, http, name), { concurrency: 'unbounded', discard: true });
        const placements = Destination.$is('Entry')(target) && !Asset.guards.pdf(asset) ? Placement.fromAsset(asset) : [];
        const ids = yield* Effect.forEach(placements, () => random.uuidV7());
        const compositions = Array.zipWith(ids, placements, (id, placement) => Composition.make({ id: Composition.fields.id.make(id), items: [placement] }));
        return { prepared: { asset, compositions, attempt, key: attempt } };
    },
    (effect, { type }) =>
        Effect.mapError(effect, (error) => ({
            name: error._tag,
            message: Match.valueTags(error, {
                MediaError: ({ reason }) => describeMediaError(type)(reason),
                SchemaError: ({ message }) => `${message}. Remove it and add new export`,
                ...refused,
            }),
        })),
);
const insertBefore = (following: ReadonlySet<Composition['id']>, compositions: readonly Composition[]) => (current: readonly Composition[]) =>
    Array.flatten(
        Array.intersperse(
            Array.span(current, ({ id }) => !following.has(id)),
            compositions,
        ),
    );
const placed = Effect.fnUntraced(
    function* (file: UppyFile<UploadMeta, Body>) {
        const { asset, compositions, attempt } = yield* Effect.fromNullishOr(file.meta.prepared);
        const [api, registry] = yield* Effect.all([PortfolioClient, AtomRegistry.AtomRegistry]);
        yield* api.assets.complete({ params: { id: asset.id, attempt } });
        const queued = registry.get(rawUppy).getFiles();
        const later = queued.values().drop(queued.findIndex(({ id }) => id === file.id) + 1);
        const following = new Set(later.flatMap(({ meta }) => meta.prepared?.compositions ?? []).map(Struct.get('id')));
        const stored = assets.modify(Record.set(asset.id, asset));
        registry.update(
            draft,
            Destination.$match(file.meta.destination, {
                Library: () => stored,
                Hero: () => Function.flow(stored, Optic.replace(hero, Array.headNonEmpty(Placement.fromAsset(asset)))),
                Entry: ({ id }) => Function.flow(stored, updateEntry(id, Struct.evolve({ compositions: insertBefore(following, compositions) }))),
            }),
        );
    },
    Effect.mapError((error) => ({
        name: error._tag,
        message: Match.valueTags(error, {
            ...refused,
            NoSuchElementError: () => 'File lost its prepared details. Remove it and add it again',
            SchemaError: () => 'Server answered in an unknown form. Retry',
        }),
    })),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const destination = Atom.make<Destination>(Destination.Library()).pipe(Atom.keepAlive);
const rawUppy = MediaUploader((get) => {
    const instance: Uppy<UploadMeta, Body> = new Uppy<UploadMeta, Body>({
        restrictions: { maxFileSize: ByteSize.toNumberUnsafe(uploadLimit), allowedFileTypes: [...Asset.mediaTypes] },
        onBeforeFileAdded: (file, queued) => {
            const target = get.registry.get(destination);
            if (Destination.$is('Hero')(target) && hasPendingHero(queued)) {
                instance.info('Finish or remove queued hero file first', 'info');
                return false;
            }
            return { ...file, meta: { ...file.meta, destination: target } };
        },
    }).use(AwsS3<UploadMeta, Body>, { shouldUseMultipart: true, limit: 3, generateObjectKey: (file: UppyFile<UploadMeta, Body>) => file.meta.prepared?.key ?? file.id, signRequest: (request) => Effect.runPromise(signed(request)) });
    instance.on('complete', () => get.registry.refresh(recoveryRequest));
    instance.on('file-removed', (file) => {
        if (file.meta.prepared !== undefined && file.progress.uploadComplete !== true) {
            get.registry.refresh(recoveryRequest);
        }
    });
    return instance;
}).pipe(Atom.keepAlive);
const preprocessing = PortfolioClient.runtime
    .atom((get) => MediaUploader.process(get(rawUppy), { prepare: { run: prepare, message: 'Reading file' }, finish: { run: placed, message: 'Saving file' } }, { concurrency: 2 }).pipe(Effect.provide(Layer.merge(SecureRandom.layerWebCrypto, FetchHttpClient.layer))))
    .pipe(Atom.keepAlive);
const uppy = Atom.make((get) => {
    const instance = get(rawUppy);
    get.mount(preprocessing);
    return instance;
}).pipe(Atom.keepAlive);
const files = MediaUploader.select(rawUppy, ({ files: queued }) => Object.values(queued)).pipe(Atom.withEquality(Equivalence.Array(Equivalence.strictEqual<UppyFile<UploadMeta, Body>>())));
const pending = Atom.make((get) => Array.filterMap(get(files), (file) => (file.progress.uploadComplete === true ? Result.failVoid : Result.succeed(file.meta.destination)))).pipe(Atom.withEquality(Equivalence.Array(Equivalence.strictEqual<Destination>())));
const Uploader = { Destination, destination, uppy, files, pending } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Uploader };
