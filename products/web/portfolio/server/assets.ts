import { Engine } from '@rasm/database/dialects/engine';
import { CacheControl } from '@rasm/http/message/cache-control';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { Array, ByteSize, Cause, Duration, Effect, Function, Option, Record, Schema, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpApiBuilder, HttpApiError } from 'effect/http-api';
import { SqlClient, type SqlError, SqlSchema, type Statement } from 'effect/sql';
import { Api } from '#/model/api';
import { Asset } from '#/model/asset';
import { PortfolioCatalog } from '#/server/catalog';

// --- [MODELS] --------------------------------------------------------------------------

const { assets, generatedPaths, references, UploadAttempt, unavailable } = PortfolioCatalog;

class Release extends Schema.Opaque<Release>()(Schema.Struct({ assetId: assets.schema.fields.id, action: Schema.Literals(['discard', 'delete']) })) {}
const AssetRead = Schema.Struct({ id: assets.schema.fields.id, width: Schema.OptionFromNullOr(Schema.Int) });
const AssetObject = Schema.Struct({ mime: Schema.String, name: Schema.OptionFromNullOr(Schema.String), published: Schema.BooleanFromBit, objectKey: Schema.String });
const Released = Schema.Struct({ objects: Schema.fromJsonString(UploadAttempt.fields.objects) });
const ReleasedKeys = Schema.String.pipe(Schema.Array, Schema.fromJsonString);
const Declared = Schema.Struct({ key: Schema.NullOr(Schema.String), attempt: Schema.NullOr(Schema.String) });
const DeclaredObject = Schema.Struct({ assetId: assets.schema.fields.id, attempt: Schema.String, key: Schema.String, size: Schema.Int, mime: Schema.String, uploadId: Schema.OptionFromNullOr(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READS]

const readAsset = Effect.fn('readAsset')(
    Function.flow(
        SqlSchema.findOne({
            Request: AssetRead,
            Result: AssetObject,
            execute: ({ id, width }) =>
                SqlClient.SqlClient.use(
                    (sql) => sql`SELECT COALESCE(r.value ->> '$.mime', a.body ->> '$.mime') AS mime, CASE WHEN r.value IS NULL THEN a.body ->> '$.name' END AS name, o.value ->> '$.key' AS ${sql('objectKey')},
                    EXISTS (SELECT 1 FROM (${references(sql)}) WHERE state = 'published' AND asset_id = a.id) AS published
                    FROM (SELECT ${id} AS id, ${width} AS width) q JOIN assets a ON a.id = q.id
                    JOIN json_each(a.uploads) u ON u.value ->> '$.id' = a.${sql('objectKey')} JOIN json_each(u.value, '$.objects') o ON o.value ->> '$.width' IS NOT DISTINCT FROM q.width
                    LEFT JOIN json_each(a.body, '$.renditions') r ON r.value ->> '$.width' = q.width
                    WHERE a.available`,
                ),
        }),
        Effect.catchTag(['SqlError', 'SchemaError'], unavailable, () => HttpApiError.NotFound.make()),
    ),
);
const readRecovery = SqlSchema.findAll({
    Request: Schema.Void,
    Result: Api.Recovery,
    execute: () =>
        SqlClient.SqlClient.use(
            (sql) => sql`SELECT id, body ->> '$.name' AS name,
            CASE WHEN removing IS TRUE THEN 'removing' WHEN ${sql('objectKey')} IS NULL THEN 'incomplete' ELSE 'cleanup' END AS status
            FROM assets WHERE NOT available OR EXISTS (SELECT 1 FROM json_each(uploads) WHERE value ->> '$.id' <> ${sql('objectKey')})`,
        ),
})(undefined).pipe(Effect.catchTag(['SqlError', 'SchemaError'], unavailable), Effect.withSpan('readRecovery'));

// --- [UPLOADS]

const declared = SqlSchema.findAll({
    Request: Declared,
    Result: DeclaredObject,
    execute: ({ key, attempt }) =>
        SqlClient.SqlClient.use(
            (sql) => sql`SELECT a.id AS ${sql('assetId')}, u.value ->> '$.id' AS attempt, o.value ->> '$.key' AS key, COALESCE(r.value ->> '$.size', a.body ->> '$.size') AS size,
            COALESCE(r.value ->> '$.mime', a.body ->> '$.mime') AS mime, o.value ->> '$.uploadId' AS ${sql('uploadId')}
            FROM assets a, json_each(a.uploads) u, json_each(u.value, '$.objects') o LEFT JOIN json_each(a.body, '$.renditions') r ON r.value ->> '$.width' = o.value ->> '$.width'
            WHERE u.value ->> '$.discard' = 0 AND a.removing IS NOT TRUE AND a.${sql('objectKey')} IS NULL
            AND (${key} IS NULL OR o.value ->> '$.key' = ${key}) AND (${attempt} IS NULL OR u.value ->> '$.id' = ${attempt})`,
        ),
});
const beginUpload = Effect.fn('beginUpload')(
    Function.flow(
        SqlSchema.findOne({
            Request: assets.schema.mapFields(Struct.pick(['id', 'body'])),
            Result: assets.schema.mapFields(Struct.pick(['objectKey'])),
            execute: (row) =>
                SqlClient.SqlClient.use(
                    (sql) => sql`INSERT INTO assets (id, body) VALUES (${row.id}, ${row.body})
                    ON CONFLICT (id) DO UPDATE SET body = CASE WHEN assets.${sql('objectKey')} IS NULL THEN json_insert(assets.body, '$.uploads[#]', excluded.body -> '$.uploads[0]') ELSE assets.body END
                    WHERE json_remove(assets.body, ${generatedPaths}) = json_remove(excluded.body, ${generatedPaths}) AND assets.removing IS NOT TRUE
                    RETURNING ${sql('objectKey')}`,
                ),
        }),
        Effect.map(Function.flow(Struct.get('objectKey'), Option.isSome)),
        Effect.catchTag(['SqlError', 'SchemaError'], unavailable, () => HttpApiError.Conflict.make()),
    ),
);
const claimed = <A, R>(statement: Effect.Effect<readonly A[], SqlError.SqlError, R>) =>
    statement.pipe(
        Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => HttpApiError.Conflict.make()),
        Effect.asVoid,
        Effect.catchTag('SqlError', unavailable),
    );
const attachUpload = Effect.fn('attachUpload')(
    (assetId: typeof Asset.Id.Type, key: string, uploadId: string) =>
        SqlClient.SqlClient.use(
            (sql) => sql`UPDATE assets SET body = json_set(body, (
                SELECT o.fullkey || '.uploadId' FROM json_each(body, '$.uploads') u, json_each(body, u.fullkey || '.objects') o WHERE o.value ->> '$.key' = ${key}
            ), ${uploadId}) WHERE id = ${assetId} AND EXISTS (
                SELECT 1 FROM json_each(uploads) u, json_each(u.value, '$.objects') o WHERE u.value ->> '$.discard' = 0 AND o.value ->> '$.key' = ${key}
            ) RETURNING id`,
        ),
    claimed,
);
const completeUpload = Effect.fn('completeUpload')(
    (assetId: typeof Asset.Id.Type, attempt: string) =>
        SqlClient.SqlClient.use(
            (sql) => sql`UPDATE assets SET body = json_insert(body, '$.objectKey', ${attempt}) WHERE id = ${assetId} AND removing IS NOT TRUE AND EXISTS (
                SELECT 1 FROM json_each(uploads) u WHERE u.value ->> '$.id' = ${attempt} AND (u.value ->> '$.discard' = 0 OR ${sql('objectKey')} IS NOT NULL)
            ) RETURNING id`,
        ),
    claimed,
);

// --- [REMOVALS]

const releaseUploads = Effect.fn('releaseUploads')(
    Function.flow(
        SqlSchema.findOne({
            Request: Release,
            Result: Released,
            execute: ({ assetId, action }) =>
                SqlClient.SqlClient.use((sql) => {
                    const pending = sql`(removing IS TRUE OR ${sql('objectKey')} IS DISTINCT FROM u.value ->> '$.id')`;
                    const discard = (discarded: Statement.Fragment) => sql`UPDATE assets SET body = json_set(body, '$.uploads', json((
                        SELECT json_group_array(json(CASE WHEN ${discarded} THEN json_set(u.value, '$.discard', json('true')) ELSE u.value END)) FROM json_each(uploads) u
                    ))) WHERE id = ${assetId}`;
                    const released = sql`SELECT (
                        SELECT json_group_array(json(o.value)) FROM json_each(a.uploads) u, json_each(u.value, '$.objects') o WHERE u.value ->> '$.discard' = 1
                    ) AS objects FROM assets a WHERE a.id = ${assetId}`;
                    const statements = {
                        discard: [discard(pending), released],
                        delete: [sql`UPDATE assets SET body = json_set(body, '$.removing', json('true')) WHERE id = ${assetId} AND NOT EXISTS (SELECT 1 FROM (${references(sql)}) WHERE asset_id = assets.id)`, discard(sql`removing IS TRUE`), sql`${released} AND a.removing IS TRUE`],
                    } as const;
                    return Effect.map(Engine.atomic(statements[action]), Array.lastNonEmpty);
                }),
        }),
        Effect.map(Struct.get('objects')),
        Effect.catchTag(['SqlError', 'SchemaError'], unavailable),
    ),
);
const finishRelease = Effect.fn('finishRelease')(
    (assetId: typeof Asset.Id.Type, keys: Array.NonEmptyReadonlyArray<string>) =>
        Effect.all([SqlClient.SqlClient, Effect.orDie(Schema.encodeEffect(ReleasedKeys)(keys))]).pipe(
            Effect.flatMap(([sql, released]) =>
                Engine.atomic([
                    sql`UPDATE assets SET body = json_set(body, '$.uploads', json((
                    SELECT json_group_array(json(value)) FROM (
                        SELECT CASE WHEN u.value ->> '$.discard' = 1
                            THEN json_set(u.value, '$.objects', json((SELECT json_group_array(json(o.value)) FROM json_each(u.value, '$.objects') o LEFT JOIN json_each(${released}) k ON k.value = o.value ->> '$.key' WHERE k.value IS NULL)))
                            ELSE u.value END AS value FROM json_each(uploads) u
                    ) WHERE value ->> '$.discard' = 0 OR json_array_length(value, '$.objects') > 0
                ))) WHERE id = ${assetId}`,
                    sql`DELETE FROM assets WHERE id = ${assetId} AND NOT available AND json_array_length(uploads) = 0`,
                ]),
            ),
        ),
    Effect.asVoid,
    Effect.catchTag('SqlError', unavailable),
);
const releaseObjects = Effect.fnUntraced(function* (release: Release) {
    const [storage, objects] = yield* Effect.all([ObjectStorage, releaseUploads(release)]);
    const [released, failures] = yield* Effect.partition(
        objects,
        ({ key, uploadId }) =>
            uploadId.pipe(
                Option.map((id) => storage.abortUpload(key, id)),
                Effect.transposeOption,
                Effect.andThen(storage.delete(key)),
                Effect.as(key),
            ),
        { concurrency: 'unbounded' },
    );
    yield* Option.liftPredicate(released, Array.isArrayNonEmpty).pipe(
        Option.map((keys) => finishRelease(release.assetId, keys)),
        Effect.transposeOption,
    );
    return yield* Effect.logError('object delete failed', ...failures.map(Cause.fail)).pipe(Effect.andThen(HttpApiError.ServiceUnavailable.make()), Effect.when(Effect.succeed(Array.isReadonlyArrayNonEmpty(failures))), Effect.asVoid);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const begin = HttpApiBuilder.handler(
    Api,
    'assets',
    'begin',
    Effect.fn('begin')(function* ({ payload }) {
        const attempt = yield* SecureRandom.SecureRandom.use((random) => random.uuidV7());
        const { id, ...metadata } = payload;
        const expected = [...Asset.Stored.matchOrElse(payload, { image: ({ renditions = [] }) => renditions }, () => []).map(({ width }) => ({ key: `${attempt}/${width}`, width })), { key: attempt }];
        const stored = yield* beginUpload({ id, body: { ...metadata, uploads: [Schema.toEncoded(UploadAttempt).make({ id: attempt, discard: false, objects: expected })] } });
        return { attempt, objects: stored ? [] : expected };
    }),
);
const sign = HttpApiBuilder.handler(
    Api,
    'assets',
    'sign',
    Effect.fn('sign')(
        function* ({ payload }) {
            const unknown = () => Api.UploadRefused.make({ reason: { _tag: 'Unknown', key: payload.key } });
            const object = yield* Effect.flatMap(declared({ key: payload.key, attempt: null }), (found) => Effect.fromOption(Array.head(found), unknown));
            yield* Option.some(payload).pipe(
                Option.filter((held): held is Extract<typeof held, { readonly uploadId: unknown }> => 'uploadId' in held && Option.isNone(object.uploadId)),
                Option.map((held) => Effect.catchTag(attachUpload(object.assetId, held.key, held.uploadId), 'Conflict', unknown)),
                Effect.transposeOption,
            );
            return yield* ObjectStorage.use((storage) => storage.sign(payload, { size: ByteSize.bytes(object.size), contentType: object.mime }));
        },
        Effect.catchTag(['SqlError', 'SchemaError', 'StorageError'], unavailable),
    ),
);
const complete = HttpApiBuilder.handler(
    Api,
    'assets',
    'complete',
    Effect.fn('complete')(
        function* ({ params: { id, attempt } }) {
            const [storage, rows] = yield* Effect.all([ObjectStorage, declared({ key: null, attempt })]);
            const held = yield* Effect.forEach(
                rows.filter(({ assetId }) => assetId === id),
                (object) => Effect.map(storage.head(object.key), (stat) => ({ object, stat })),
                { concurrency: 'unbounded' },
            );
            const missing = held.filter(({ stat }) => Option.isNone(stat)).map(({ object }) => object.key);
            yield* Option.liftPredicate(missing, Array.isArrayNonEmpty).pipe(
                Option.map((keys) => Api.UploadRefused.make({ reason: { _tag: 'Missing', keys } })),
                Effect.transposeOption,
            );
            const differing = held.find(({ object, stat }) => Option.exists(stat, ({ size, contentType }) => ByteSize.toNumberUnsafe(size) !== object.size || contentType !== object.mime));
            yield* Option.fromUndefinedOr(differing).pipe(
                Option.map(({ object }) => Api.UploadRefused.make({ reason: { _tag: 'Size', key: object.key } })),
                Effect.transposeOption,
            );
            yield* completeUpload(id, attempt);
        },
        Effect.catchTag(['SqlError', 'SchemaError', 'StorageError'], unavailable),
    ),
);
const read = HttpApiBuilder.handler(
    Api,
    'assets',
    'read',
    Effect.fn('read')(function* ({ params }) {
        const [storage, { objectKey, mime, name, published }] = yield* Effect.all([ObjectStorage, readAsset(params)]);
        yield* Effect.when(
            Effect.catchTag(Identity.requireAllowed, ['Unauthorized', 'Forbidden'], () => HttpApiError.NotFound.make()),
            Effect.succeed(!published),
        );
        return yield* storage.serve({ key: objectKey, mime, ...Record.getSomes({ filename: name }), ...(published && { cacheControl: yield* Schema.encodeEffect(CacheControl)({ private: true, 'max-age': Duration.days(1) }).pipe(Effect.orDie) }) }, { disposition: 'inline' });
    }),
);
const assetGroup = HttpApiBuilder.group(Api, 'assets', (handlers) =>
    handlers.handleAll({
        begin,
        sign,
        complete,
        recovery: () => readRecovery,
        discard: ({ params }) => releaseObjects({ assetId: params.id, action: 'discard' }).pipe(Effect.catchTag('NoSuchElementError', () => HttpApiError.NotFound.make())),
        delete: ({ params }) => releaseObjects({ assetId: params.id, action: 'delete' }).pipe(Effect.catchTag('NoSuchElementError', () => HttpApiError.Conflict.make())),
        read,
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { assetGroup };
