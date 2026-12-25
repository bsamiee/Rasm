import { Database } from '@rasm/database/database';
import { ContentSecurityPolicy } from '@rasm/http/policy/content-security';
import { ResponsePolicy } from '@rasm/http/policy/response';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { HtmlRenderer } from '@rasm/web-hosting/html/renderer';
import { Preference } from '@rasm/web-ui/preference';
import { Array, Effect, Layer, Match, Record, Schema, SchemaGetter } from 'effect';
import { HttpRouter, HttpServerRequest, HttpStatus } from 'effect/http';
import { HttpApiBuilder, HttpApiError, HttpApiSchema } from 'effect/http-api';
import { AtomRegistry } from 'effect/reactivity';
import { SqlClient, SqlSchema } from 'effect/sql';
import { Router } from 'effect/ui';
import { Api } from '#/model/api';
import { Asset } from '#/model/asset';
import { Portfolio } from '#/model/portfolio';
import { Tables } from '#/server/tables';
import { Site } from '#/site/page';
import { SiteRoute } from '#/site/route';

// --- [VALUES] --------------------------------------------------------------------------

const { documents, generatedPaths, guardStorage, references } = Tables;
const TREE_SEGMENT = /\.(?<key>[^.\[]+)|\[(?<index>\d+)\]/gv;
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
} as const satisfies ContentSecurityPolicy;

// --- [TYPES] ---------------------------------------------------------------------------

const TreePath = Schema.String.pipe(
    Schema.decodeTo(Api.PlacementConflictError.fields.placements.value.fields.path, {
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
const decodeDocument = Schema.decodeEffect(Portfolio.Data);
const readDocument = Effect.fn('readDocument')(
    function* (state: Parameters<typeof findDocument>[0]) {
        const { revision, data } = yield* findDocument(state);
        return { revision, data: yield* decodeDocument({ portfolio: data.portfolio, assets: Record.map(data.assets, Api.locate) }) };
    },
    Effect.catchTag('NoSuchElementError', Effect.die),
    guardStorage,
);
const storeDraft = SqlSchema.findOne({
    Request: Schema.Struct({ body: documents.schema.fields.body, publish: Schema.Boolean, revision: documents.schema.fields.revision }),
    Result: Schema.Struct({ revision: documents.schema.fields.revision, stored: Schema.BooleanFromBit, unplaced: Schema.Struct({ path: TreePath, assetId: Api.PlacementConflictError.fields.placements.value.fields.assetId }).pipe(Schema.Array, Schema.fromJsonString) }),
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
            return Effect.map(Database.atomic([save, ...(publish ? [published] : []), current]), Array.lastNonEmpty);
        }),
});
const writeDocument = Effect.fn('writeDocument')(
    function* (request: Parameters<typeof storeDraft>[0]) {
        const stored = yield* storeDraft(request);
        return yield* Match.value(stored).pipe(
            Match.when({ stored: true }, ({ revision }) => Effect.succeed(HttpApiSchema.withHeaders({ body: undefined, headers: { 'draft-etag': revision } }))),
            Match.when({ revision: request.revision }, ({ revision, unplaced }) => (Array.isReadonlyArrayNonEmpty(unplaced) ? Api.PlacementConflictError.of(unplaced) : Api.PreconditionFailedError.of(revision))),
            Match.orElse(({ revision }) => Api.PreconditionFailedError.of(revision)),
        );
    },
    Effect.catchTag('NoSuchElementError', Effect.die),
    guardStorage,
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
        '*',
        Effect.fn('page')(function* () {
            const [{ data }, session, request] = yield* Effect.all([readDocument('published'), Identity.session, HttpServerRequest.HttpServerRequest], { concurrency: 'unbounded' });
            const { origin } = yield* Effect.fromOption(HttpServerRequest.toURL(request), () => HttpApiError.BadRequest.make());
            const services = yield* Layer.build(Layer.merge(Router.static({ routes: SiteRoute, url: request.url }), AtomRegistry.layerOptions({ initialValues: [Preference.initial(request)] })));
            const route = yield* Effect.provideContext(Router.currentRoute(SiteRoute), services);
            const found = SiteRoute.match(route, { Work: ({ search: { project } }) => project === undefined || data.portfolio.entries.some(({ id }) => id === project), NotFound: () => false });
            const contentSecurityPolicy = import.meta.env.PROD && session === 'allowed' ? ContentSecurityPolicy.merge(SITE_CSP, { 'connect-src': [(yield* ObjectStorage.use(({ endpoint }) => endpoint)).origin] }) : SITE_CSP;
            return yield* HtmlRenderer.render(Site, { origin, published: data, route, session }, { status: HttpStatus.fromLiteral(found ? 'OK' : 'NotFound'), ...(import.meta.env.PROD && { responses: ResponsePolicy.make({ contentSecurityPolicy }) }) }).pipe(Effect.provideContext(services));
        }, guardStorage),
    ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Documents };
