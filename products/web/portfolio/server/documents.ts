import { Database } from '@rasm/database/database';
import { ContentSecurityPolicy } from '@rasm/http/policy/content-security';
import { ResponsePolicy } from '@rasm/http/policy/response';
import { ObjectStorage } from '@rasm/object-storage/storage';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { HtmlRenderer } from '@rasm/web-hosting/html/renderer';
import { htmlRoutes } from '@rasm/web-hosting/html/routes';
import { Preference } from '@rasm/web-ui/preference';
import { Array, Effect, Function, Layer, Schema, SchemaGetter } from 'effect';
import { HttpServerRequest, HttpStatus } from 'effect/http';
import { HttpApiBuilder, HttpApiError, HttpApiSchema } from 'effect/http-api';
import { AtomRegistry } from 'effect/reactivity';
import { SqlClient, SqlSchema } from 'effect/sql';
import { Api } from '#/model/api';
import { Asset } from '#/model/asset';
import { Portfolio } from '#/model/portfolio';
import { Tables } from '#/server/tables';
import { SitePage } from '#/site/page';
import { SiteRoute } from '#/site/route';

// --- [VALUES] --------------------------------------------------------------------------

const { documents, orServiceUnavailable, references } = Tables;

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

const JsonPath = Schema.String.pipe(Schema.decodeTo(Schema.Array(Schema.Union([Schema.FiniteFromString, Schema.String])), { decode: SchemaGetter.transform((fullkey) => fullkey.match(/[^$.\[\]]+/gv) ?? []), encode: SchemaGetter.forbiddenEncoding }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readDocument = Effect.fn('Documents.read')(
    Function.flow(
        SqlSchema.findOne({
            Request: documents.schema.fields.state,
            Result: Schema.Struct({ revision: documents.schema.fields.revision, data: Schema.fromJsonString(Portfolio.Document) }),
            execute: (state) =>
                SqlClient.SqlClient.use(
                    (sql) => sql`SELECT COALESCE(d.revision, 0) AS revision, json_object('portfolio', json(COALESCE(d.body, json_object())), 'assets', json((
                        SELECT json_group_object(a.id, json_set(a.body, '$.id', a.id)) FROM assets a WHERE a.available AND (s.state = 'draft' OR a.id IN (SELECT asset_id FROM (${references(sql)}) WHERE state = s.state))
                    ))) AS data FROM (SELECT ${state} AS state) s LEFT JOIN documents d ON d.state = s.state`,
                ),
        }),
        Effect.catchTag('NoSuchElementError', Effect.die),
        orServiceUnavailable,
    ),
);

const storeDraft = SqlSchema.findOne({
    Request: Schema.Struct({ body: documents.schema.fields.body, publish: Schema.Boolean, revision: documents.schema.fields.revision }),
    Result: Schema.Struct({ revision: documents.schema.fields.revision, stored: Schema.BooleanFromBit, unplaced: Schema.Struct({ path: JsonPath, assetId: Asset.Id }).pipe(Schema.Array, Schema.fromJsonString) }),
    execute: ({ body, publish, revision }) =>
        SqlClient.SqlClient.use((sql) => {
            const unplaced = sql`SELECT r.fullkey, r.asset_id FROM (${references(sql, sql`(SELECT 'draft' AS state, ${body} AS body)`)}) r
                LEFT JOIN assets a ON a.id = r.asset_id AND a.available AND a.body ->> '$.kind' = COALESCE(r.placement ->> '$.kind', ${'image' satisfies (typeof Asset.Type)['kind']})
                    AND COALESCE(r.placement ->> '$.page', 1) <= COALESCE(json_array_length(a.body, '$.pages'), 1)
                WHERE a.id IS NULL`;
            const save = sql`INSERT INTO documents (state, body, revision) SELECT 'draft', ${body}, ${revision + 1}
                WHERE COALESCE((SELECT revision FROM documents WHERE state = 'draft'), 0) = ${revision} AND NOT EXISTS (${unplaced})
                ON CONFLICT (state) DO UPDATE SET body = excluded.body, revision = excluded.revision WHERE documents.body <> excluded.body`;
            const published = sql`INSERT INTO documents (state, body, revision) SELECT 'published', body, revision FROM documents WHERE state = 'draft' AND body = ${body}
                ON CONFLICT (state) DO UPDATE SET body = excluded.body, revision = excluded.revision`;
            const current = sql`SELECT COALESCE(d.revision, 0) AS revision, d.body IS ${body} AS stored, (SELECT json_group_array(json_object('path', u.fullkey, 'assetId', u.asset_id)) FROM (${unplaced}) u) AS unplaced
                FROM (SELECT 'draft' AS state) s LEFT JOIN documents d ON d.state = s.state`;
            return Effect.map(Database.atomic([save, ...(publish ? [published] : []), current]), Array.lastNonEmpty);
        }),
});

const writeDocument = Effect.fn('Documents.write')(
    function* (request: Parameters<typeof storeDraft>[0]) {
        const { revision, stored, unplaced } = yield* storeDraft(request);
        yield* stored ? Effect.void : Array.match(revision === request.revision ? unplaced : [], { onEmpty: () => Effect.fail(Api.Refusal.cases.PreconditionFailed.make({ revision })), onNonEmpty: (placements) => Effect.fail(Api.Refusal.cases.PlacementConflict.make({ placements })) });
        return HttpApiSchema.withHeaders({ body: undefined, headers: { 'draft-etag': revision } });
    },
    Effect.catchTag('NoSuchElementError', Effect.die),
    orServiceUnavailable,
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Documents = Layer.merge(
    HttpApiBuilder.group(Api, 'documents', (handlers) =>
        handlers.handleAll({
            draft: () => Effect.map(readDocument('draft'), ({ data, revision }) => HttpApiSchema.withHeaders({ body: data, headers: { 'draft-etag': revision } })),
            save: ({ payload, headers }) => writeDocument({ body: payload, publish: false, revision: headers['if-match'] }),
            publish: ({ payload, headers }) => writeDocument({ body: payload, publish: true, revision: headers['if-match'] }),
        }),
    ),
    htmlRoutes(
        SiteRoute,
        Effect.fn('Documents.page')(function* (route, response) {
            const [{ data }, session, request] = yield* Effect.all([readDocument('published'), Identity.session, HttpServerRequest.HttpServerRequest], { concurrency: 'unbounded' });
            const { origin } = yield* Effect.fromOption(HttpServerRequest.toURL(request), () => HttpApiError.BadRequest.make());
            const status = SiteRoute.match(route, { Work: ({ search: { project } }) => (project === undefined || data.portfolio.entries.some(({ id }) => id === project) ? response.status : HttpStatus.fromLiteral('NotFound')), NotFound: () => response.status });
            const contentSecurityPolicy = import.meta.env.PROD && session === 'allowed' ? ContentSecurityPolicy.merge(SITE_CSP, { 'connect-src': [(yield* ObjectStorage.use(({ endpoint }) => endpoint)).origin] }) : SITE_CSP;
            return yield* HtmlRenderer.render(SitePage, { origin, published: data, route, session }, { status, ...(import.meta.env.PROD && { responses: ResponsePolicy.make({ contentSecurityPolicy }) }) }).pipe(Effect.provide(AtomRegistry.layerOptions({ initialValues: [Preference.initial(request)] })));
        }, orServiceUnavailable),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Documents };
