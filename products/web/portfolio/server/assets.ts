import { CacheControl } from '@rasm/http/message/cache-control';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { Array, type ByteSize, Duration, Effect, Equal, Option, Schema, Struct } from 'effect';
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
                          Effect.map((written) => Option.as(Array.head(written), answer)),
                      ),
            ),
        ),
        Effect.repeat({ until: Option.isSome }),
        Effect.flatMap(Effect.fromOption),
    );

// --- [UPLOADS]

const withoutPreview = (file: Readonly<Record<string, unknown>>) => Struct.omit(file, ['dynamicRange', 'placeholder']);
const filesOf = ({ renditions = [], size, mime }: { readonly size: ByteSize.ByteSize; readonly mime: string; readonly renditions?: readonly { readonly width: number; readonly size: ByteSize.ByteSize; readonly mime: string }[] }) => [...renditions, { width: undefined, size, mime }];
const verify = Effect.fnUntraced(function* (body: Body, objects: Body['uploads'][number]['objects']) {
    const storage = yield* ObjectStorage;
    const arrived = yield* Effect.forEach(objects, ({ key, width }) => Effect.map(storage.head(key), (held) => ({ key, held, declared: filesOf(body).find((file) => file.width === width) })), { concurrency: 'unbounded' });
    const refuse = (reason: 'Missing' | 'Mismatch', refused: typeof arrived) => Array.match(refused.map(Struct.get('key')), { onEmpty: () => Effect.void, onNonEmpty: (keys) => Effect.fail(Api.Refusal.cases.UploadRefused.make({ reason, keys })) });
    yield* refuse(
        'Missing',
        arrived.filter(({ held }) => Option.isNone(held)),
    );
    yield* refuse(
        'Mismatch',
        arrived.filter(({ held, declared }) => !Option.exists(held, ({ size, contentType }) => Equal.equals({ size, mime: contentType }, { size: declared?.size, mime: declared?.mime }))),
    );
});
const release = Effect.fn('Assets.release')(
    function* (id: typeof Asset.Id.Type) {
        const storage = yield* ObjectStorage;
        const released = yield* modify(id, (body) => {
            const uploads = body.uploads.map((upload) => ({ ...upload, discard: body.removing === true || upload.id !== body.objectKey }));
            return Effect.succeed([uploads.filter(Struct.get('discard')), Option.some({ ...body, uploads })]);
        });
        const objects = released.flatMap(Struct.get('objects'));
        yield* Effect.forEach(objects, ({ key, uploadId }) => (uploadId === undefined ? Effect.void : storage.abortUpload(key, uploadId)), { concurrency: 'unbounded', discard: true });
        yield* storage.delete(objects.map(Struct.get('key')));
        const gone = new Set(released.map(Struct.get('id')));
        yield* modify(id, (body) => {
            const uploads = body.uploads.filter((upload) => !gone.has(upload.id));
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
                const objects = filesOf(file).map(({ width }) => (width === undefined ? { key: attempt } : { key: `${attempt}/${width}`, width }));
                yield* assets.ensure([{ id, body: { ...file, uploads: [] } }]);
                return yield* modify(id, (body) => {
                    const { uploads, objectKey, removing = false, ...stored } = body;
                    return removing || !Equal.equals(withoutPreview(stored), withoutPreview(file))
                        ? HttpApiError.Conflict.make()
                        : Effect.succeed([{ attempt, objects: objectKey === undefined ? objects : [] }, Option.some(objectKey === undefined ? { ...body, ...file, uploads: [...uploads, { id: attempt, discard: false, objects }] } : body)]);
                });
            },
            Effect.catchTag('NoSuchElementError', () => HttpApiError.Conflict.make()),
            orServiceUnavailable,
        ),
        sign: ({ params: { id, attempt }, payload }) =>
            modify(id, (body) =>
                Array.findFirst(body.uploads, (upload) => upload.id === attempt && !upload.discard && body.objectKey === undefined && body.removing !== true).pipe(
                    Option.flatMap(({ objects }) => Array.findFirst(objects, ({ key }) => key === payload.key)),
                    Option.flatMap(({ width }) => Array.findFirst(filesOf(body), (file) => file.width === width)),
                    Effect.fromOption,
                    Effect.map((file) => [file, Option.some('uploadId' in payload ? { ...body, uploads: body.uploads.map((upload) => ({ ...upload, objects: upload.objects.map((object) => (object.key === payload.key ? { uploadId: payload.uploadId, ...object } : object)) })) } : body)]),
                ),
            ).pipe(
                Effect.catchTag('NoSuchElementError', () => Effect.fail(Api.Refusal.cases.UploadRefused.make({ reason: 'Unknown', keys: [payload.key] }))),
                Effect.flatMap(({ size, mime }) => ObjectStorage.use((storage) => storage.sign(payload, { size, contentType: mime }))),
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
                Effect.flatMap((others) => (others ? release(id) : Effect.void)),
                Effect.catchTag(['NoSuchElementError', 'NotFound'], () => HttpApiError.Conflict.make()),
                orServiceUnavailable,
                Effect.withSpan('Assets.complete'),
            ),
        discard: ({ params: { id } }) => release(id).pipe(orServiceUnavailable),
        delete: Effect.fn('Assets.delete')(function* ({ params: { id } }) {
            const [marked, held] = yield* Effect.all([markRemoving(id), assets.exists({ id })]);
            yield* held && Option.isNone(marked) ? HttpApiError.Conflict.make() : release(id);
        }, orServiceUnavailable),
        read: Effect.fn('Assets.read')(
            function* ({ params: { id, width } }) {
                const { body, published } = yield* readAsset(id);
                yield* published ? Effect.void : Effect.catchTag(Identity.requireAllowed, ['Unauthorized', 'Forbidden'], () => HttpApiError.NotFound.make());
                const stored = body.uploads.filter((upload) => upload.id === body.objectKey).flatMap(Struct.get('objects'));
                const [{ key }, { mime }] = yield* Effect.fromOption(Option.all([Array.findFirst(stored, (object) => object.width === width), Array.findFirst(filesOf(body), (file) => file.width === width)]));
                return yield* ObjectStorage.use((storage) => storage.serve({ key, mime, ...(width === undefined && { filename: body.name }), ...(published && { cacheControl: publishedCache }) }, { disposition: 'inline' }));
            },
            Effect.catchTag('NoSuchElementError', () => HttpApiError.NotFound.make()),
            orServiceUnavailable,
        ),
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Assets };
