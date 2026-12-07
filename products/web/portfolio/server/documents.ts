import { Engine } from '@rasm/database/engine';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { Renderer } from '@rasm/web-hosting/html/renderer';
import { Security } from '@rasm/web-hosting/http/security';
import { Array, Effect, Match, Schema, SchemaGetter } from 'effect';
import { HttpEffect, HttpRouter } from 'effect/http';
import { HttpApiBuilder, HttpApiSchema } from 'effect/http-api';
import { AtomRegistry } from 'effect/reactivity';
import { SqlClient, SqlSchema } from 'effect/sql';
import { Api, PlacementConflict, PreconditionFailed } from '#/model/api';
import type { ImageAsset } from '#/model/asset';
import { PortfolioData } from '#/model/portfolio';
import { PortfolioCatalog } from '#/server/catalog';
import { Site } from '#/site/site';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { documents, generatedPaths, references, unavailable } = PortfolioCatalog;
const TREE_SEGMENT = /\.(?<key>[^.[]+)|\[(?<index>\d+)\]/gu;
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
} as const satisfies Parameters<typeof Security.csp.serialize>[0];

// --- [MODELS] --------------------------------------------------------------------------

const TreePath = Schema.String.pipe(
    Schema.decodeTo(PlacementConflict.fields.placements.value.fields.path, {
        decode: SchemaGetter.transform((fullkey) =>
            fullkey
                .matchAll(TREE_SEGMENT)
                .map(({ groups }) => groups?.['key'] ?? Number(groups?.['index']))
                .toArray(),
        ),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const findDocument = SqlSchema.findOne({
    Request: documents.schema.fields.state,
    Result: Schema.Struct({ revision: documents.schema.fields.revision, data: Schema.fromJsonString(PortfolioData) }),
    execute: (requested) =>
        SqlClient.SqlClient.use(
            (sql) => sql`SELECT COALESCE(d.revision, 0) AS revision, json_object('portfolio', json(COALESCE(d.body, json_object())), 'assets', json((
            SELECT json_group_object(a.id, json_set(json_remove(a.body, ${generatedPaths}), '$.id', a.id)) FROM assets a
            WHERE a.available AND (s.state = 'draft' OR a.id IN (SELECT asset_id FROM (${references(sql)}) WHERE state = s.state))
        ))) AS data
        FROM (SELECT ${requested} AS state) s LEFT JOIN documents d ON d.state = s.state`,
        ),
});
const readDocument = Effect.fn('readDocument')(
    function* (requested: typeof documents.schema.fields.state.Type) {
        return yield* findDocument(requested);
    },
    Effect.catchTag('NoSuchElementError', Effect.die),
    Effect.catchTag(['SqlError', 'SchemaError'], unavailable),
);
const storeDraft = SqlSchema.findOne({
    Request: Schema.Struct({ body: documents.schema.fields.body, publish: Schema.Boolean, revision: documents.schema.fields.revision }),
    Result: Schema.Struct({
        revision: documents.schema.fields.revision,
        stored: Schema.BooleanFromBit,
        unplaced: Schema.Struct({ path: TreePath, assetId: PlacementConflict.fields.placements.value.fields.assetId }).pipe(Schema.Array, Schema.fromJsonString),
    }),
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
        CASE WHEN COALESCE(MAX(body = ${body}), 0) = 0 AND COALESCE(MAX(revision), 0) = ${revision}
            THEN (SELECT json_group_array(json_object('path', u.fullkey, 'assetId', u.asset_id)) FROM (${unplaced}) u)
            ELSE '[]'
        END AS unplaced
        FROM documents WHERE state = 'draft'`;
            return Effect.map(Engine.atomic([save, ...(publish ? [published] : []), current]), Array.lastNonEmpty);
        }),
});
const writeDocument = Effect.fn('writeDocument')(
    function* (request: { readonly body: typeof documents.schema.fields.body.Type; readonly publish: boolean; readonly revision: typeof documents.schema.fields.revision.Type }) {
        const stored = yield* storeDraft(request);
        return yield* Match.value(stored).pipe(
            Match.when({ stored: true }, ({ revision: current }) => Effect.succeed(HttpApiSchema.withHeaders({ body: undefined, headers: { 'draft-etag': current } }))),
            Match.when({ revision: request.revision }, ({ revision: current, unplaced }) => (Array.isReadonlyArrayNonEmpty(unplaced) ? PlacementConflict.make({ placements: unplaced }) : PreconditionFailed.make({ revision: current }))),
            Match.orElse(({ revision: current }) => PreconditionFailed.make({ revision: current })),
        );
    },
    Effect.catchTag('NoSuchElementError', Effect.die),
    Effect.catchTag(['SqlError', 'SchemaError'], unavailable),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const documentGroup = HttpApiBuilder.group(Api, 'documents', (handlers) =>
    handlers.handleAll({
        draft: () => Effect.map(readDocument('draft'), ({ data, revision }) => HttpApiSchema.withHeaders({ body: data, headers: { 'draft-etag': revision } })),
        save: ({ payload, headers }) => writeDocument({ body: payload, publish: false, revision: headers['if-match'] }),
        publish: ({ payload, headers }) => writeDocument({ body: payload, publish: true, revision: headers['if-match'] }),
    }),
);
const resolvePageCsp = (session: Effect.Success<typeof Identity.session>) => {
    if (!import.meta.env.PROD) {
        return Effect.undefined;
    }
    if (session === 'allowed') {
        return Effect.map(
            ObjectStorage.use(({ endpoint }) => endpoint),
            ({ origin }) => Security.csp.merge(SITE_CSP, { 'connect-src': [origin] }),
        );
    }
    return Effect.succeed(SITE_CSP);
};
const page = HttpRouter.add(
    'GET',
    '/',
    Effect.fn('page')(
        function* () {
            const [{ data: published }, session] = yield* Effect.all([readDocument('published'), Identity.session], { concurrency: 'unbounded' });
            const csp = yield* resolvePageCsp(session);
            return yield* Renderer.render(Site, { published, session }, { includeProps: true, ...(csp === undefined ? {} : { csp }) }).pipe(Effect.provide(AtomRegistry.layer));
        },
        Effect.catchTag('StorageError', unavailable),
        HttpEffect.withPreResponseHandler((_, response) => Effect.succeed(Security.noStore(response))),
    ),
);

const Documents = { group: documentGroup, page } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Documents };
