import { CacheControl } from '@rasm/http/message/cache-control';
import { PresignedUrl } from '@rasm/object-storage/presigned-url';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { Array, ByteSize, Duration, Effect, Equal, Option, Predicate, Schema, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpApiBuilder, HttpApiError } from 'effect/http-api';
import { SqlClient, SqlSchema } from 'effect/sql';
import { Api } from '#/model/api';
import { Asset } from '#/model/asset';
import { Tables } from '#/server/tables';

// --- [VALUES] --------------------------------------------------------------------------

const { assets, orServiceUnavailable, references } = Tables;
const publishedCache = CacheControl.make({ private: true, 'max-age': Duration.days(1) }).header;

// --- [TYPES] ---------------------------------------------------------------------------

type Body = (typeof assets.schema.Type)['body'];

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

const readAsset = SqlSchema.findOne({
    Request: Asset.Id,
    Result: Schema.Struct({ body: assets.schema.fields.body, published: Schema.BooleanFromBit }),
    execute: (id) => SqlClient.SqlClient.use((sql) => sql`SELECT body, EXISTS (SELECT 1 FROM (${references(sql)}) WHERE state = 'published' AND asset_id = assets.id) AS published FROM assets WHERE id = ${id} AND available`),
});

const markRemoving = SqlSchema.findOneOption({
    Request: Asset.Id,
    Result: Schema.Struct({ id: Asset.Id }),
    execute: (id) => SqlClient.SqlClient.use((sql) => sql`UPDATE assets SET body = json_set(body, '$.removing', json('true')), revision = revision + 1 WHERE id = ${id} AND NOT EXISTS (SELECT 1 FROM (${references(sql)}) WHERE asset_id = assets.id) RETURNING id`),
});

const modify = Effect.fnUntraced(
    function* <A, E, R>(id: typeof Asset.Id.Type, decide: (body: Body) => Effect.Effect<readonly [answer: A, next: Option.Option<Body>], E, R>) {
        const { body, revision } = yield* Effect.flatMap(assets.get({ id }), Effect.fromOption);
        const [answer, next] = yield* decide(body);
        const write = () => Option.match(next, { onNone: () => assets.delete({ id, revision }), onSome: (changed) => assets.update({ id, revision }, { body: changed, revision: revision + 1 }) });
        return Option.contains(next, body) ? Option.some(answer) : Option.as(Array.head(yield* write()), answer);
    },
    Effect.repeat({ until: Option.isSome }),
    Effect.flatMap(Effect.fromOption),
);

// --- [UPLOADS]

const withoutPreview = (file: Readonly<Record<string, unknown>>) => Struct.omit(file, ['dynamicRange', 'placeholder']);

const createUpload = (body: Body, attempt: string, file: typeof Asset.Type) => {
    const variants = (items: (typeof Asset.Sheet.Type)['renditions'], sheet?: number) => (items ?? []).map(({ width }) => ({ key: [attempt, sheet, width].filter(Predicate.isNotUndefined).join('/'), width, ...(sheet !== undefined && { sheet }) }));
    const previews = Asset.match(file, { image: ({ renditions }) => variants(renditions), pdf: ({ pages }) => pages.flatMap((page, index) => variants(page.renditions, index + 1)), video: () => [] });
    const objects = [...previews, { key: attempt }];
    const uploads = [...body.uploads.map((upload) => ({ ...upload, discard: true })), { id: attempt, discard: false, objects }];
    return [{ attempt, objects }, Option.some({ ...body, uploads })] as const;
};

const fileAt = (body: Body, { sheet, width }: typeof Asset.StoredObject.Type): Option.Option<Pick<Body, 'size' | 'mime'>> => {
    const page = body.kind === 'pdf' && sheet !== undefined ? body.pages[sheet - 1] : undefined;
    const image = body.kind === 'image' && sheet === undefined ? body : page;
    return sheet === undefined && width === undefined ? Option.some(body) : Array.findFirst(image?.renditions ?? [], (rendition) => rendition.width === width);
};

const partBytes = (size: Body['size'], partNumber: number) => {
    const partSize = PresignedUrl.partSize(ByteSize.toNumberUnsafe(size));
    return ByteSize.subtract(size, ByteSize.bytes((partNumber - 1) * partSize)).pipe(Option.filter(Predicate.not(ByteSize.isZero)), Option.map(ByteSize.min(ByteSize.bytes(partSize))));
};

const inspect = Effect.fnUntraced(function* (body: Body, objects: Body['uploads'][number]['objects']) {
    const storage = yield* ObjectStorage;
    const results = yield* Effect.forEach(
        objects,
        (object) =>
            Effect.map(storage.head(object.key), (stored) =>
                Option.match(stored, {
                    onNone: () => ({ object, state: 'Missing' as const }),
                    onSome: ({ size, contentType }) => {
                        const matches = Option.exists(fileAt(body, object), (expected) => expected.mime === contentType && Equal.equals(expected.size, size));
                        return { object, state: matches ? ('Stored' as const) : ('Mismatch' as const) };
                    },
                }),
            ),
        { concurrency: 16 },
    );
    return Array.groupBy(results, ({ state }) => state);
});

const release = Effect.fn('Assets.release')(
    function* (id: typeof Asset.Id.Type) {
        const storage = yield* ObjectStorage;
        const discardedUploads = yield* modify(id, (body) => {
            const uploads = body.uploads.map((upload) => ({ ...upload, discard: body.removing === true || upload.id !== body.objectKey }));
            return Effect.succeed([uploads.filter(Struct.get('discard')), Option.some({ ...body, uploads })]);
        });
        const objects = discardedUploads.flatMap(Struct.get('objects'));
        yield* Effect.forEach(objects, ({ key, uploadId }) => (uploadId === undefined ? Effect.void : storage.abortUpload(key, uploadId)), { concurrency: 'unbounded', discard: true });
        yield* storage.delete(objects.map(Struct.get('key')));
        const discardedIds = new Set(discardedUploads.map(Struct.get('id')));
        yield* modify(id, (body) => {
            const uploads = body.uploads.filter((upload) => !discardedIds.has(upload.id));
            return Effect.succeed([undefined, Array.isReadonlyArrayEmpty(uploads) ? Option.none() : Option.some({ ...body, uploads })]);
        });
    },
    Effect.catchTag('NoSuchElementError', () => HttpApiError.NotFound.make()),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Assets = HttpApiBuilder.group(Api, 'assets', (handlers) =>
    handlers.handleAll({
        incomplete: () =>
            assets.select().pipe(
                Effect.map((rows) =>
                    rows.flatMap(({ id, body: { name, objectKey, removing = false, uploads } }) => {
                        const states = { removing, incomplete: objectKey === undefined, leftover: uploads.some((upload) => upload.id !== objectKey) };
                        return Array.fromNullishOr(Struct.keys(states).find((status) => states[status])).map((status) => ({ id, name, status }));
                    }),
                ),
                orServiceUnavailable,
            ),
        begin: Effect.fn('Assets.begin')(
            function* ({ payload }) {
                const { id, ...file } = payload;
                const attempt = yield* SecureRandom.SecureRandom.use((random) => random.uuidV7());
                yield* assets.ensure([{ id, body: { ...file, uploads: [] } }]);
                return yield* modify(
                    id,
                    Effect.fnUntraced(function* (body) {
                        const { uploads, objectKey, removing = false, ...stored } = body;
                        yield* removing || !Equal.equals(withoutPreview(stored), withoutPreview(file)) ? HttpApiError.Conflict.make() : Effect.void;
                        const openUpload = uploads.findLast(({ id: attemptId, discard }) => (objectKey === undefined ? !discard : attemptId === objectKey));
                        const updatedBody = objectKey === undefined ? { ...body, ...file } : body;
                        const inspected = yield* inspect(updatedBody, objectKey === undefined ? (openUpload?.objects ?? []) : []);
                        return openUpload !== undefined && inspected.Mismatch === undefined ? ([{ attempt: openUpload.id, objects: (inspected.Missing ?? []).map(({ object }) => object) }, Option.some(updatedBody)] as const) : createUpload(updatedBody, attempt, payload);
                    }),
                );
            },
            Effect.catchTag('NoSuchElementError', () => HttpApiError.Conflict.make()),
            orServiceUnavailable,
        ),
        sign: ({ params: { id, attempt }, payload }) =>
            modify(id, (body) =>
                Array.findFirst(body.uploads, (upload) => upload.id === attempt && !upload.discard && body.objectKey === undefined && body.removing !== true).pipe(
                    Option.flatMap(({ objects }) => Array.findFirst(objects, ({ key }) => key === payload.key)),
                    Option.flatMap((object) => fileAt(body, object)),
                    Option.flatMap(({ size, mime }) => Option.map(PresignedUrl.Upload.guards.UploadPart(payload) ? partBytes(size, payload.partNumber) : Option.some(size), (requestSize) => ({ size: requestSize, contentType: mime }))),
                    Effect.fromOption,
                    Effect.map((options) => [options, Option.some('uploadId' in payload ? { ...body, uploads: body.uploads.map((upload) => ({ ...upload, objects: upload.objects.map((object) => (object.key === payload.key ? { ...object, uploadId: payload.uploadId } : object)) })) } : body)]),
                ),
            ).pipe(
                Effect.catchTag('NoSuchElementError', () => Effect.fail(Api.Refusal.cases.UploadRefused.make({ reason: 'Unknown', keys: [payload.key] }))),
                Effect.flatMap((options) => ObjectStorage.use((storage) => storage.sign(payload, options))),
                orServiceUnavailable,
                Effect.withSpan('Assets.sign'),
            ),
        complete: ({ params: { id, attempt } }) =>
            modify(
                id,
                Effect.fnUntraced(function* (body) {
                    const { objects } = yield* Effect.fromOption(Array.findFirst(body.removing === true ? [] : body.uploads, (upload) => upload.id === attempt && (!upload.discard || body.objectKey !== undefined)));
                    const inspected = yield* inspect(body, body.objectKey === undefined ? objects : []);
                    const rejected = inspected.Missing ?? inspected.Mismatch;
                    yield* rejected === undefined ? Effect.void : Effect.fail(Api.Refusal.cases.UploadRefused.make({ reason: inspected.Missing === undefined ? 'Mismatch' : 'Missing', keys: Array.map(rejected, ({ object }) => object.key) }));
                    return [body.uploads.length > 1, Option.some({ objectKey: attempt, ...body })];
                }),
            ).pipe(
                Effect.flatMap((hasOtherUploads) => (hasOtherUploads ? release(id) : Effect.void)),
                Effect.catchTag(['NoSuchElementError', 'NotFound'], () => HttpApiError.Conflict.make()),
                orServiceUnavailable,
                Effect.withSpan('Assets.complete'),
            ),
        discard: ({ params: { id } }) => release(id).pipe(orServiceUnavailable),
        delete: Effect.fn('Assets.delete')(function* ({ params: { id } }) {
            const [removal, isStored] = yield* Effect.all([markRemoving(id), assets.exists({ id })]);
            yield* isStored && Option.isNone(removal) ? HttpApiError.Conflict.make() : release(id);
        }, orServiceUnavailable),
        read: Effect.fn('Assets.read')(
            function* ({ params: { id, width }, query: { sheet } }) {
                const { body, published } = yield* readAsset(id);
                yield* published ? Effect.void : Effect.catchTag(Identity.requireAllowed, ['Unauthorized', 'Forbidden'], () => HttpApiError.NotFound.make());
                const object = yield* Effect.fromOption(Array.findFirst(body.uploads, (upload) => upload.id === body.objectKey).pipe(Option.flatMap(({ objects }) => Array.findFirst(objects, (candidate) => candidate.sheet === sheet && candidate.width === width))));
                const { mime } = yield* Effect.fromOption(fileAt(body, object));
                return yield* ObjectStorage.use((storage) => storage.serve({ key: object.key, mime, ...(width === undefined && { filename: body.name }), ...(published && { cacheControl: publishedCache }) }, { disposition: 'inline' }));
            },
            Effect.catchTag('NoSuchElementError', () => HttpApiError.NotFound.make()),
            orServiceUnavailable,
        ),
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Assets };
