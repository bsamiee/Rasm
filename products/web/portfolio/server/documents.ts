import { Engine } from '@rasm/database/dialects/engine';
import { ResponsePolicy } from '@rasm/http/policy/response';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { Renderer } from '@rasm/web-hosting/html/renderer';
import { Appearance } from '@rasm/web-ui/appearance';
import { Array, Effect, Match, Option, Record, Schema, SchemaGetter } from 'effect';
import { HttpEffect, HttpRouter, HttpServerRequest } from 'effect/http';
import { HttpApiBuilder, HttpApiSchema } from 'effect/http-api';
import { AtomRegistry } from 'effect/reactivity';
import { SqlClient, SqlSchema } from 'effect/sql';
import { Api } from '#/model/api';
import { Asset } from '#/model/asset';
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
} as const satisfies NonNullable<ResponsePolicy['contentSecurity']>;

// --- [MODELS] --------------------------------------------------------------------------

const TreePath = Schema.String.pipe(
    Schema.decodeTo(Api.PlacementConflict.fields.placements.value.fields.path, {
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
    Result: Schema.Struct({ revision: documents.schema.fields.revision, data: Schema.fromJsonString(Schema.Struct({ portfolio: Schema.Unknown, assets: Schema.Record(Asset.Id, Asset.Stored) })) }),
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
    function* (state: Parameters<typeof findDocument>[0]) {
        const { revision, data } = yield* findDocument(state);
        return { revision, data: yield* Schema.decodeEffect(PortfolioData)({ portfolio: data.portfolio, assets: Record.map(data.assets, Api.locate) }) };
    },
    Effect.catchTag('NoSuchElementError', Effect.die),
    Effect.catchTag(['SqlError', 'SchemaError'], unavailable),
);
const storeDraft = SqlSchema.findOne({
    Request: Schema.Struct({ body: documents.schema.fields.body, publish: Schema.Boolean, revision: documents.schema.fields.revision }),
    Result: Schema.Struct({
        revision: documents.schema.fields.revision,
        stored: Schema.BooleanFromBit,
        unplaced: Schema.Struct({ path: TreePath, assetId: Api.PlacementConflict.fields.placements.value.fields.assetId }).pipe(Schema.Array, Schema.fromJsonString),
    }),
    execute: ({ body, publish, revision }) =>
        SqlClient.SqlClient.use((sql) => {
            const draft = sql`(SELECT 'draft' AS state, ${body} AS body)`;
            const unplaced = sql`SELECT r.fullkey, r.asset_id FROM (${references(sql, draft)}) r
        LEFT JOIN assets a ON a.id = r.asset_id AND a.available AND a.body ->> '$.kind' = coalesce(r.placement ->> '$.kind', ${'image' satisfies (typeof Asset.cases.image.Type)['kind']})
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
    function* (request: Parameters<typeof storeDraft>[0]) {
        const stored = yield* storeDraft(request);
        return yield* Match.value(stored).pipe(
            Match.when({ stored: true }, ({ revision }) => Effect.succeed(HttpApiSchema.withHeaders({ body: undefined, headers: { 'draft-etag': revision } }))),
            Match.when({ revision: request.revision }, ({ revision, unplaced }) => (Array.isReadonlyArrayNonEmpty(unplaced) ? Api.PlacementConflict.make({ placements: unplaced }) : Api.PreconditionFailed.make({ revision }))),
            Match.orElse(({ revision }) => Api.PreconditionFailed.make({ revision })),
        );
    },
    Effect.catchTag('NoSuchElementError', Effect.die),
    Effect.catchTag(['SqlError', 'SchemaError'], unavailable),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Documents = {
    group: HttpApiBuilder.group(Api, 'documents', (handlers) =>
        handlers.handleAll({
            draft: () => Effect.map(readDocument('draft'), ({ data, revision }) => HttpApiSchema.withHeaders({ body: data, headers: { 'draft-etag': revision } })),
            save: ({ payload, headers }) => writeDocument({ body: payload, publish: false, revision: headers['if-match'] }),
            publish: ({ payload, headers }) => writeDocument({ body: payload, publish: true, revision: headers['if-match'] }),
        }),
    ),
    page: HttpRouter.add(
        'GET',
        '/',
        Effect.fn('page')(
            function* () {
                const [{ data }, session] = yield* Effect.all([readDocument('published'), Identity.session], { concurrency: 'unbounded' });
                const request = yield* HttpServerRequest.HttpServerRequest;
                const responses = yield* Option.liftPredicate(session, () => import.meta.env.PROD).pipe(
                    Option.map((held) =>
                        held === 'allowed'
                            ? Effect.map(
                                  ObjectStorage.use(({ endpoint }) => endpoint),
                                  ({ origin }) => ResponsePolicy.make({ contentSecurity: ResponsePolicy.mergeContentSecurity(SITE_CSP, { 'connect-src': [origin] }) }),
                              )
                            : Effect.succeed(ResponsePolicy.make({ contentSecurity: SITE_CSP })),
                    ),
                    Effect.transposeOption,
                );
                return yield* Renderer.render(
                    Site,
                    { published: data, session },
                    {
                        includeProps: true,
                        ...responses.pipe(
                            Option.map((policy) => ({ responses: policy })),
                            Option.getOrUndefined,
                        ),
                    },
                ).pipe(Effect.provide(AtomRegistry.layerOptions({ initialValues: [Appearance.initial(request)] })));
            },
            Effect.catchTag('StorageError', unavailable),
            HttpEffect.withPreResponseHandler((_, response) => Effect.succeed(ResponsePolicy.noStore(response))),
        ),
    ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Documents };
