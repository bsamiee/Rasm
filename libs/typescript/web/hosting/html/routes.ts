import { Array, Effect, Layer, Option, String } from 'effect';
import { HttpRouter, HttpServerRequest, HttpServerResponse, HttpStatus, UrlParams } from 'effect/http';
import { Router } from 'effect/ui';

// --- [COMPOSITION] ---------------------------------------------------------------------

const htmlRoutes = <U extends Router.Routes, E, R>(routes: U, page: (route: U['Type'], options: { readonly status: number }) => Effect.Effect<HttpServerResponse.HttpServerResponse, E, R>) =>
    HttpRouter.add(
        'GET',
        '*',
        Effect.fnUntraced(
            function* (request) {
                const { route, redirected, invalid, notFound } = yield* Effect.fromOption(routes.resolve(request.url));
                const remainingParams = Array.reduce(invalid, UrlParams.fromInput(Option.map(HttpServerRequest.toURL(request), ({ searchParams }) => searchParams).pipe(Option.getOrElse(() => []))), UrlParams.remove);
                return yield* redirected || invalid.length > 0
                    ? Effect.succeed(HttpServerResponse.redirect(redirected ? routes.print(route) : [routes.printPath(route), UrlParams.toString(remainingParams)].filter(String.isNonEmpty).join('?'), { status: HttpStatus.fromLiteral(invalid.length > 0 ? 'Found' : 'MovedPermanently') }))
                    : Effect.flatMap(Layer.build(Router.static({ routes, url: request.url })), (router) => Effect.provideContext(page(route, { status: HttpStatus.fromLiteral(notFound ? 'NotFound' : 'OK') }), router));
            },
            Effect.catchTag('NoSuchElementError', () => Effect.succeed(HttpServerResponse.empty({ status: HttpStatus.fromLiteral('NotFound') }))),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { htmlRoutes };
