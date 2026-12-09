import { Catalog } from '@rasm/database/catalog';
import { Table } from '@rasm/database/schema/table';
import type { ObjectStorageError } from '@rasm/object-storage/errors';
import { Cause, Effect, Predicate, Schema } from 'effect';
import { HttpApiError } from 'effect/http-api';
import { type SqlClient, type SqlError, Statement } from 'effect/sql';
import { Asset } from '#/model/asset';
import { Portfolio } from '#/model/portfolio';

// --- [MODELS] --------------------------------------------------------------------------

const documents = Table.make('documents', { state: Schema.Literals(['draft', 'published']), body: Schema.fromJsonString(Portfolio.Stored), revision: Schema.Natural }, { key: ['state'], defaults: { revision: 0 } });
const UploadAttempt = Schema.Struct({ id: Schema.String, discard: Schema.Boolean, objects: Schema.Array(Schema.Struct({ key: Schema.String, width: Schema.optionalKey(Schema.Int), uploadId: Schema.OptionFromOptionalKey(Schema.String) })) });
const assets = Table.make(
    'assets',
    { id: Asset.Id, body: Schema.fromJsonString(Schema.Unknown), objectKey: Schema.OptionFromNullOr(Schema.String), removing: Schema.NullOr(Schema.BooleanFromBit), uploads: UploadAttempt.pipe(Schema.Array, Schema.fromJsonString, Schema.OptionFromNullOr), available: Schema.BooleanFromBit },
    {
        generated: {
            objectKey: { from: 'body', path: ['objectKey'] },
            removing: { from: 'body', path: ['removing'] },
            uploads: { from: 'body', path: ['uploads'] },
            available: { where: { objectKey: { not: null }, removing: { not: [1] } } },
        },
    },
);
const catalog = Catalog.make({ tables: [documents, assets], retired: ['reconcile_revision', 'owner'] });
const generatedPaths = Statement.csv(assets.jsonPaths.map((path) => Statement.fragment([Statement.parameter(path)])));

// --- [OPERATIONS] ----------------------------------------------------------------------

const guardStorage = <A, E, R>(effect: Effect.Effect<A, E, R>) =>
    Effect.catchIf(
        effect,
        (error): error is Extract<E, SqlError.SqlError | Schema.SchemaError | ObjectStorageError> => Predicate.isTagged(error, 'SqlError') || Predicate.isTagged(error, 'SchemaError') || Predicate.isTagged(error, 'ObjectStorageError'),
        (error) => Cause.fail(error).pipe(Effect.logError, Effect.andThen(HttpApiError.ServiceUnavailable.make())),
    );
const references = (sql: SqlClient.SqlClient, source: Statement.Fragment = sql`${sql(documents.name)}`) => sql`SELECT d.state, j.value AS asset_id, j.fullkey, j.json -> j.path AS placement
    FROM ${source} d, json_tree(d.body) j WHERE j.key = 'assetId' AND j.type = 'text'`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const Tables = { assets, catalog, documents, generatedPaths, guardStorage, references, UploadAttempt } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tables };
