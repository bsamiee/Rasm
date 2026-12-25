import { ResponsePolicy } from '@rasm/http/policy/response';
import { Effect, Layer, Option } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpRouter, HttpServerResponse } from 'effect/http';
import type { Component, Router, View } from 'effect/ui';
import { type BrowserHost, HtmlServer } from 'effect/ui/html';
import { layerHttp } from 'effect/ui/html/HtmlServerHttp';
import { HtmlRenderer } from '#/html/renderer';

// --- [COMPOSITION] ---------------------------------------------------------------------

const htmlRoutes = <Name extends string, Model, Msg, Events, R, V extends View.Elements, U extends Router.Routes, L = unknown>(
    component: Component.Members<Name, { readonly route: U['Type'] }, Model, Msg, Events, R, V, L> & BrowserHost.HtmlRoot<V>,
    { template = '/', ...stated }: Omit<Parameters<typeof layerHttp<Name, Model, Msg, Events, R, V, U>>[1], 'document'> & Pick<NonNullable<Parameters<typeof HtmlRenderer.render>[2]>, 'noncePlaceholder' | 'responses' | 'template'>,
) =>
    Layer.unwrap(
        Effect.gen(function* () {
            const [renderer, random] = yield* Effect.all([HtmlRenderer, SecureRandom.SecureRandom]);
            const { responses = ResponsePolicy.make({}), noncePlaceholder, ...options } = { ...renderer.page, ...stated };
            const fill = yield* renderer.template(template, noncePlaceholder);
            const issued = HttpRouter.middleware((respond) =>
                responses.issue().pipe(
                    Effect.provideService(SecureRandom.SecureRandom, random),
                    Effect.flatMap(({ headers, nonces }) => respond.pipe(Effect.provideService(HtmlServer.Nonce, Option.getOrUndefined(nonces.script)), Effect.map(HttpServerResponse.setHeaders({ ...headers, ...renderer.document })))),
                ),
            );
            return layerHttp(component, { ...options, document: (page) => fill(page, page.nonce ?? '') }).pipe(Layer.provide(issued.layer));
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { htmlRoutes };
