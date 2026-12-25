import { Database } from '@rasm/database/database';
import { Table } from '@rasm/database/schema/table';
import type { ObjectStorageError } from '@rasm/object-storage/errors';
import { Cause, Effect, Predicate, Schema, Struct } from 'effect';
import { HttpApiError } from 'effect/http-api';
import type { SqlClient, SqlError, Statement } from 'effect/sql';
import { Asset } from '#/model/asset';
import { Portfolio } from '#/model/portfolio';

// --- [TYPES] ---------------------------------------------------------------------------

const documents = Table.make('documents', { state: Schema.Literals(['draft', 'published']), body: Schema.fromJsonString(Portfolio.Stored), revision: Schema.Natural }, { key: ['state'], defaults: { revision: 0 } });

const Upload = Schema.Struct({ id: Schema.String, discard: Schema.Boolean, objects: Schema.Array(Schema.Struct({ key: Schema.String, width: Schema.optionalKey(Schema.Int), uploadId: Schema.optionalKey(Schema.String) })) });
const createBodySchema = <F extends Schema.Struct.Fields & { readonly id: Schema.Top }>({ fields }: { readonly fields: F }) => Schema.Struct({ ...Struct.omit(fields, ['id']), uploads: Schema.Array(Upload), objectKey: Schema.optionalKey(Schema.String), removing: Schema.optionalKey(Schema.Boolean) });
const assets = Table.make(
    'assets',
    {
        id: Asset.Id,
        body: Asset.mapMembers(([image, video, pdf]) => [createBodySchema(image), createBodySchema(video), createBodySchema(pdf)]).pipe(Schema.fromJsonString),
        revision: Schema.Natural,
        objectKey: Schema.NullOr(Schema.String),
        removing: Schema.NullOr(Schema.BooleanFromBit),
        available: Schema.BooleanFromBit,
    },
    { defaults: { revision: 0 }, generated: { objectKey: { from: 'body', path: ['objectKey'] }, removing: { from: 'body', path: ['removing'] }, available: { where: { objectKey: { not: null }, removing: { not: 1 } } } }, retired: ['uploads'] },
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Tables = {
    assets,
    database: Database.make({ tables: [documents, assets], retired: ['reconcile_revision', 'owner'] }),
    documents,
    orServiceUnavailable: <A, E, R>(effect: Effect.Effect<A, E, R>) =>
        Effect.catchIf(
            effect,
            (error): error is Extract<E, SqlError.SqlError | Schema.SchemaError | ObjectStorageError> => Predicate.isTagged(error, 'SqlError') || Predicate.isTagged(error, 'SchemaError') || Predicate.isTagged(error, 'ObjectStorageError'),
            (error) => Cause.fail(error).pipe(Effect.logError, Effect.andThen(HttpApiError.ServiceUnavailable.make())),
        ),
    references: (sql: SqlClient.SqlClient, source: Statement.Fragment = sql`${sql(documents.name)}`) => sql`SELECT d.state, j.value AS asset_id, j.fullkey, j.json -> j.path AS placement
    FROM ${source} d, json_tree(d.body) j WHERE j.key = 'assetId' AND j.type = 'text'`,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tables };
