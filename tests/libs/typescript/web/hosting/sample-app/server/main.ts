import { ResponsePolicy } from '@rasm/http/policy/response';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { WebHost } from '@rasm/web-hosting/host';
import { HtmlRenderer } from '@rasm/web-hosting/html/renderer';
import { htmlRoutes } from '@rasm/web-hosting/html/routes';
import { serveApp } from '@rasm/web-hosting/serve';
import { Config, Effect, Layer, Schema } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpRouter, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { KeyValueStore } from 'effect/persistence';
import { Route } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Workflow } from 'effect/workflow';
import { hosting } from '#/sample-app/hosting';

// --- [VALUES] --------------------------------------------------------------------------

const responses = ResponsePolicy.make({ contentSecurityPolicy: { 'default-src': ["'none'"], 'script-src': ["'self'"] } });

// --- [TYPES] ---------------------------------------------------------------------------

const Export = Workflow.make('Export', { payload: { sheet: Schema.String }, success: Schema.String, idempotencyKey: ({ sheet }) => sheet });
const PrintSearch = Schema.Struct({ template: Schema.String });
const SheetRoute = Route.union({ Sheet: Route.make('/sheets/:sheet', { params: { sheet: Schema.String } }), NotFound: Route.make('/*') });

const DrawingsPage = Html.component({ name: 'DrawingsPage', model: Schema.Struct({}), message: Schema.Never }).make({ init: () => ({}), update: ($) => $.model, view: (h) => h.h1('Drawings') });

const SheetPage = Html.component({ name: 'SheetPage', props: Schema.Struct({ route: SheetRoute }), model: Schema.Struct({}), message: Schema.Never }).make({
    init: () => ({}),
    update: ($) => $.model,
    view: (h) => h.h1(SheetRoute.match(h.props.route, { Sheet: ({ params: { sheet } }) => `Sheet ${sheet}`, NotFound: () => 'Sheet not found' })),
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

export default serveApp(hosting, ({ NOTES, EXPORTS, DOWNLOADS }, { archive }) =>
    Layer.mergeAll(
        Export.toLayer(({ sheet }) =>
            SecureRandom.SecureRandom.use((random) => random.uuidV4()).pipe(
                Effect.map((id) => `${sheet} ${id}`),
                Effect.orDie,
            ),
        ),
        HttpRouter.add('GET', '/', HtmlRenderer.render(DrawingsPage, {}, { responses })),
        HttpRouter.add(
            'GET',
            '/print',
            Effect.flatMap(HttpServerRequest.schemaSearchParams(PrintSearch), ({ template }) => HtmlRenderer.render(DrawingsPage, {}, { template, responses })),
        ),
        HttpRouter.add('GET', '/downloads', Effect.as(DOWNLOADS('A-101'), HttpServerResponse.text('A-101'))),
        HttpRouter.add('GET', '/session', Effect.map(Identity.session, HttpServerResponse.text)),
        HttpRouter.add('GET', '/token', Config.NonEmptyString('TOKEN').pipe(Effect.match({ onSuccess: () => 'set', onFailure: ({ message }) => message }), Effect.map(HttpServerResponse.text))),
        htmlRoutes(SheetRoute, (route, options) => HtmlRenderer.render(SheetPage, { route }, { ...options, responses })),
        HttpRouter.addAll(
            Effect.gen(function* () {
                const services = yield* Effect.context<Layer.Success<typeof NOTES> | Layer.Success<typeof EXPORTS>>();
                const notes = yield* KeyValueStore.KeyValueStore;
                yield* archive(notes.set('north', 'Archived elevation'));
                return [
                    HttpRouter.route('POST', '/notes', WebHost.use(({ waitUntil }) => waitUntil(notes.set('north', 'Quay elevation').pipe(Effect.delay('50 millis')))).pipe(Effect.as(HttpServerResponse.empty()))),
                    HttpRouter.route(
                        'GET',
                        '/notes',
                        notes.get('north').pipe(
                            Effect.map((note = '') => HttpServerResponse.text(note)),
                            Effect.orDie,
                        ),
                    ),
                    HttpRouter.route('POST', '/exports', Export.execute({ sheet: 'A-101' }).pipe(Effect.map(HttpServerResponse.text), Effect.provideContext(services))),
                ];
            }),
        ),
    ).pipe(Layer.provide([NOTES, EXPORTS])),
);
