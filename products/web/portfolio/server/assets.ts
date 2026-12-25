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
const modify = <A, E, R>(id: typeof Asset.Id.Type, decide: (body: Body) => Effect.Effect<readonly [answer: A, next: Option.Option<Body>], E, R>) =>
    assets.get({ id }).pipe(
        Effect.flatMap(Effect.fromOption),
        Effect.flatMap(({ body, revision }) =>
            Effect.flatMap(decide(body), ([answer, next]) =>
                Equal.equals(next, Option.some(body))
                    ? Effect.succeedSome(answer)
                    : next.pipe(
                          Option.match({ onNone: () => assets.delete({ id, revision }), onSome: (changed) => assets.update({ id, revision }, { body: changed, revision: revision + 1 }) }),
                          Effect.map((rows) => Option.as(Array.head(rows), answer)),
                      ),
            ),
        ),
        Effect.repeat({ until: Option.isSome }),
        Effect.flatMap(Effect.fromOption),
    );

// --- [UPLOADS]

const withoutPreview = (file: Readonly<Record<string, unknown>>) => Struct.omit(file, ['dynamicRange', 'placeholder']);
const listFiles = ({ size, mime, renditions, pages }: Pick<Body, 'size' | 'mime'> & Partial<Pick<typeof Asset.cases.image.Type, 'renditions'> & Pick<typeof Asset.cases.pdf.Type, 'pages'>>) => [
    ...(renditions ?? []).map((rendition) => ({ ...rendition, sheet: undefined })),
    ...(pages ?? []).flatMap((page, index) => (page.renditions ?? []).map((rendition) => ({ ...rendition, sheet: index + 1 }))),
    { sheet: undefined, width: undefined, size, mime },
];
const isSameFile =
    ({ sheet, width }: { readonly sheet?: number | undefined; readonly width?: number | undefined }) =>
    (file: { readonly sheet?: number | undefined; readonly width?: number | undefined }) =>
        file.sheet === sheet && file.width === width;
const sizeOfRequest = (request: typeof PresignedUrl.Upload.Type, size: Body['size']) =>
    PresignedUrl.Upload.matchOrElse(
        request,
        {
            UploadPart: ({ partNumber }) => {
                const partSize = PresignedUrl.partSize(ByteSize.toNumberUnsafe(size));
                return ByteSize.subtract(size, ByteSize.bytes((partNumber - 1) * partSize)).pipe(Option.filter(Predicate.not(ByteSize.isZero)), Option.map(ByteSize.min(ByteSize.bytes(partSize))));
            },
        },
        () => Option.some(size),
    );
const inspect = (body: Body, objects: Body['uploads'][number]['objects']) => {
    const files = listFiles(body);
    return ObjectStorage.use((storage) =>
        Effect.forEach(
            objects,
            (object) =>
                Effect.map(storage.head(object.key), (storedObject) => {
                    const expected = files.find(isSameFile(object));
                    return { ...object, state: Option.match(storedObject, { onNone: () => 'Missing' as const, onSome: ({ size, contentType }) => (Equal.equals({ size, mime: contentType }, { size: expected?.size, mime: expected?.mime }) ? ('Stored' as const) : ('Mismatch' as const)) }) };
                }),
            { concurrency: 16 },
        ),
    );
};
const verify = Effect.fnUntraced(function* (body: Body, objects: Body['uploads'][number]['objects']) {
    const inspectedObjects = yield* inspect(body, objects);
    yield* Effect.forEach(['Missing', 'Mismatch'] as const, (reason) => Array.match(inspectedObjects.filter(({ state }) => state === reason).map(Struct.get('key')), { onEmpty: () => Effect.void, onNonEmpty: (keys) => Effect.fail(Api.Refusal.cases.UploadRefused.make({ reason, keys })) }), { discard: true });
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
                        return Struct.keys(states)
                            .filter((status) => states[status])
                            .slice(0, 1)
                            .map((status) => ({ id, name, status }));
                    }),
                ),
                orServiceUnavailable,
            ),
        begin: Effect.fn('Assets.begin')(
            function* ({ payload: { id, ...file } }) {
                const attempt = yield* SecureRandom.SecureRandom.use((random) => random.uuidV7());
                const objects = listFiles(file).map(({ sheet, width }) => ({ key: [attempt, sheet, width].filter(Predicate.isNotUndefined).join('/'), ...(sheet !== undefined && { sheet }), ...(width !== undefined && { width }) }));
                yield* assets.ensure([{ id, body: { ...file, uploads: [] } }]);
                return yield* modify(
                    id,
                    Effect.fnUntraced(function* (body) {
                        const { uploads, objectKey, removing = false, ...stored } = body;
                        yield* removing || !Equal.equals(withoutPreview(stored), withoutPreview(file)) ? HttpApiError.Conflict.make() : Effect.void;
                        const openUpload = Array.findLast(uploads, ({ id: attemptId, discard }) => (objectKey === undefined ? !discard : attemptId === objectKey));
                        const updatedBody = objectKey === undefined ? { ...body, ...file } : body;
                        const inspectedObjects = yield* inspect(updatedBody, objectKey === undefined ? Option.toArray(openUpload).flatMap(Struct.get('objects')) : []);
                        return Option.match(
                            Option.filter(openUpload, () => inspectedObjects.every(({ state }) => state !== 'Mismatch')),
                            {
                                onNone: () => [{ attempt, objects }, Option.some({ ...updatedBody, uploads: [...uploads.map((upload) => ({ ...upload, discard: true })), { id: attempt, discard: false, objects }] })] as const,
                                onSome: ({ id: attemptId }) => [{ attempt: attemptId, objects: inspectedObjects.filter(({ state }) => state === 'Missing') }, Option.some(updatedBody)] as const,
                            },
                        );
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
                    Option.flatMap((object) => Array.findFirst(listFiles(body), isSameFile(object))),
                    Option.flatMap(({ size, mime }) => Option.map(sizeOfRequest(payload, size), (requestSize) => ({ size: requestSize, contentType: mime }))),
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
                    yield* body.objectKey === undefined ? verify(body, objects) : Effect.void;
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
                const objects = body.uploads.filter((upload) => upload.id === body.objectKey).flatMap(Struct.get('objects'));
                const [{ key }, { mime }] = yield* Effect.fromOption(Option.all([Array.findFirst(objects, isSameFile({ sheet, width })), Array.findFirst(listFiles(body), isSameFile({ sheet, width }))]));
                return yield* ObjectStorage.use((storage) => storage.serve({ key, mime, ...(width === undefined && { filename: body.name }), ...(published && { cacheControl: publishedCache }) }, { disposition: 'inline' }));
            },
            Effect.catchTag('NoSuchElementError', () => HttpApiError.NotFound.make()),
            orServiceUnavailable,
        ),
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Assets };
