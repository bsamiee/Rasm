import { Engine } from '@rasm/database/engine';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Identity } from '@rasm/web-hosting/identity';
import { Renderer } from '@rasm/web-hosting/rendering/renderer';
import { Security } from '@rasm/web-hosting/security';
import { Array, Effect, Function, Match, Schema, SchemaGetter } from 'effect';
import { HttpRouter } from 'effect/http';
import { HttpApiBuilder, HttpApiSchema } from 'effect/http-api';
import { SqlClient, SqlSchema } from 'effect/sql';
import { Api, PlacementConflict, PreconditionFailed } from '#/model/api';
import { AssetId, type ImageAsset } from '#/model/asset';
import { Portfolio, PortfolioData, type StoredPortfolio } from '#/model/portfolio';
import { documents, generatedPaths, references, unavailable } from '#/server/catalog';
import { sitePage } from '#/site/page.tsx';

// --- [CONSTANTS] -----------------------------------------------------------------------

const treeSegment = /\.(?<key>[^.[]+)|\[(?<index>\d+)\]/gu;
const SITE_CSP = {
    'default-src': ["'self'"],
    'connect-src': ["'self'"],
    'object-src': ["'none'"],
    'base-uri': ["'self'"],
    'form-action': ["'self'"],
    'frame-ancestors': ["'none'"],
    'script-src': ["'self'", "'wasm-unsafe-eval'"],
    'style-src': ["'self'", "'unsafe-inline'"],
    'img-src': ["'self'", 'data:', 'blob:'],
    'media-src': ["'self'", 'blob:'],
    'worker-src': ["'self'", 'blob:'],
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const TreePath = Schema.String.pipe(
    Schema.decodeTo(Schema.Array(Schema.Union([Schema.String, Schema.Int])), {
        decode: SchemaGetter.transform((fullkey) =>
            fullkey
                .matchAll(treeSegment)
                .map(([, key, index]: readonly (string | undefined)[]) => key ?? Number(index))
                .toArray(),
        ),
        encode: SchemaGetter.transform((path) => ['$', ...path.map((segment) => (typeof segment === 'number' ? `[${segment}]` : `.${segment}`))].join('')),
    }),
);
const Stored = Schema.Struct({ revision: documents.schema.fields.revision, data: Schema.fromJsonString(PortfolioData) });
const Draft = Schema.Struct({ revision: documents.schema.fields.revision, stored: Schema.BooleanFromBit, unplaced: Schema.Struct({ path: TreePath, assetId: AssetId }).pipe(Schema.Array, Schema.fromJsonString) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const empty = Effect.orDie(Schema.encodeEffect(Schema.fromJsonString(Portfolio))(Portfolio.make({})));
const readDocument = Effect.fn('readDocument')(
    Function.flow(
        SqlSchema.findOne({
            Request: documents.schema.fields.state,
            Result: Stored,
            execute: Effect.fnUntraced(function* (requested) {
                const [sql, body] = yield* Effect.all([SqlClient.SqlClient, empty]);
                return yield* sql`SELECT COALESCE(d.revision, 0) AS revision, json_object('portfolio', json(COALESCE(d.body, ${body})), 'assets', json((
                SELECT json_group_object(a.id, json_set(json_remove(a.body, ${generatedPaths}), '$.id', a.id)) FROM assets a
                WHERE a.available AND (s.state = 'draft' OR a.id IN (SELECT asset_id FROM (${references(sql)}) WHERE state = s.state))
            ))) AS data
            FROM (SELECT ${requested} AS state) s LEFT JOIN documents d ON d.state = s.state`;
            }),
        }),
        Effect.catchTag('NoSuchElementError', Effect.die),
        Effect.catchTag(['SqlError', 'SchemaError'], unavailable),
    ),
);
const storeDraft = SqlSchema.findOne({
    Request: Schema.Struct({ body: documents.schema.fields.body, publish: Schema.Boolean, revision: documents.schema.fields.revision }),
    Result: Draft,
    execute: ({ body, publish, revision }) =>
        SqlClient.SqlClient.use((sql) => {
            const draft = sql`(SELECT 'draft' AS state, ${body} AS body)`;
            const unplaced = sql`SELECT r.fullkey, r.asset_id FROM (${references(sql, draft)}) r
            LEFT JOIN assets a ON a.id = r.asset_id AND a.available AND a.body ->> '$.kind' = coalesce(r.placement ->> '$.kind', ${'image' satisfies ImageAsset['kind']})
                AND (r.placement ->> '$.page' IS NULL OR r.placement ->> '$.page' <= json_array_length(a.body, '$.pages'))
            WHERE a.id IS NULL`;
            const save = sql`INSERT INTO documents (state, body, revision) SELECT 'draft', ${body}, ${revision + 1} FROM (SELECT 1) n LEFT JOIN documents d ON d.state = 'draft'
            WHERE COALESCE(d.revision, 0) = ${revision} AND NOT EXISTS (SELECT 1 FROM (${unplaced}) u)
            ON CONFLICT (state) DO UPDATE SET body = excluded.body, revision = excluded.revision WHERE documents.body IS DISTINCT FROM excluded.body`;
            const published = sql`INSERT INTO documents (state, body, revision) SELECT 'published', body, revision FROM documents WHERE state = 'draft' AND body = ${body}
            ON CONFLICT (state) DO UPDATE SET body = excluded.body, revision = excluded.revision
            WHERE (documents.body, documents.revision) IS DISTINCT FROM (excluded.body, excluded.revision)`;
            const current = sql`SELECT COALESCE(MAX(revision), 0) AS revision, COALESCE(MAX(body = ${body}), 0) AS stored,
            (SELECT json_group_array(json_object('path', u.fullkey, 'assetId', u.asset_id)) FROM (${unplaced}) u) AS unplaced
            FROM documents WHERE state = 'draft'`;
            return Effect.map(Engine.atomic([save, ...(publish ? [published] : []), current]), Array.lastNonEmpty);
        }),
});
const writeDocument = Effect.fn('writeDocument')(
    function* (portfolio: StoredPortfolio, publish: boolean, revision: number) {
        return yield* Match.value(yield* storeDraft({ body: portfolio, publish, revision })).pipe(
            Match.when({ stored: true }, ({ revision: stored }) => Effect.succeed(HttpApiSchema.withHeaders({ body: undefined, headers: { 'draft-etag': stored } }))),
            Match.when({ revision, unplaced: Schema.is(PlacementConflict.fields.placements) }, ({ unplaced }) => PlacementConflict.make({ placements: unplaced })),
            Match.orElse(({ revision: stored }) => PreconditionFailed.make({ revision: stored })),
        );
    },
    Effect.catchTag('NoSuchElementError', Effect.die),
    Effect.catchTag(['SqlError', 'SchemaError'], unavailable),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const documentGroup = HttpApiBuilder.group(Api, 'documents', (handlers) =>
    handlers.handleAll({
        draft: () => Effect.map(readDocument('draft'), ({ data, revision }) => HttpApiSchema.withHeaders({ body: data, headers: { 'draft-etag': revision } })),
        save: ({ payload, headers }) => writeDocument(payload, false, headers['if-match']),
        publish: ({ payload, headers }) => writeDocument(payload, true, headers['if-match']),
    }),
);
const page = HttpRouter.add(
    'GET',
    '/',
    Effect.fn('page')(
        function* () {
            const [{ data: published }, session, { origin }] = yield* Effect.all([readDocument('published'), Identity.session, ObjectStorage.use(({ endpoint }) => endpoint)], { concurrency: 'unbounded' });
            return yield* Renderer.render(sitePage, { published, session }, import.meta.env.PROD ? { csp: Security.csp.merge(SITE_CSP, { 'connect-src': [origin] }) } : {});
        },
        Effect.catchTag(['HostingError', 'StorageError'], unavailable),
        Effect.map(Security.noStore),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { documentGroup, page };
