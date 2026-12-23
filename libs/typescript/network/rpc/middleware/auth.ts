import { Context, Effect, Function, Option, Predicate, type Scope } from 'effect';
import { Headers } from 'effect/http';
import { RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const BEARER_PATTERN = /^[\t ]*bearer[\t ]+(?<token>[\u{21}-\u{7E}]+)[\t ]*$/iv;

// --- [TYPES] ---------------------------------------------------------------------------

type ServerContext = Parameters<RpcMiddleware.RpcMiddleware<never, RpcError, never>>[1];

type AuthId<I, Name extends string> = RpcMiddleware.ServiceClass<never, Name, I, typeof RpcError, never, never, false> extends abstract new (_: never) => infer Id ? Id : never;

// --- [OPERATIONS] ----------------------------------------------------------------------

const Auth = <I, S, const Name extends string>(tag: Context.Key<I, S>, id: Name) => {
    const middleware = RpcMiddleware.Service<AuthId<I, Name>, { readonly provides: I }>()(id, { error: RpcError });
    const server = <R = never>(verify: (context: ServerContext) => Effect.Effect<S, RpcError, R | Scope.Scope>): Effect.Effect<AuthId<I, Name>['Service'], never, R> =>
        Effect.map(Effect.context<R>(), (services) =>
            middleware.of((effect, context) =>
                Effect.provideServiceEffect(
                    effect,
                    tag,
                    Effect.updateContext(verify(context), (request: Context.Context<Scope.Scope>) => Context.merge(services, request)),
                ),
            ),
        );

    return Object.assign(middleware, {
        server,
        bearer: <R = never>(verify: (token: string, context: ServerContext) => Effect.Effect<S, RpcError, R | Scope.Scope>) =>
            server(
                Effect.fnUntraced(function* (context) {
                    const raw = yield* Effect.fromOption(Headers.get(context.headers, 'authorization'), () => RpcError.of({ _tag: 'Unauthorized', detail: 'missing authorization header' }, context.rpc._tag));
                    const token = yield* Effect.fromOption(Option.fromUndefinedOr(BEARER_PATTERN.exec(raw)?.groups?.['token']), () => RpcError.of({ _tag: 'Unauthorized', detail: 'invalid bearer token' }, context.rpc._tag));
                    return yield* verify(token, context);
                }),
            ),

        client: <R = never>(token: string | Effect.Effect<string, RpcError, R>, options?: { readonly scheme?: string | undefined; readonly header?: undefined } | { readonly header: string; readonly scheme?: undefined }): RpcMiddleware.RpcMiddlewareClient<RpcError, never, R> => {
            const { header, format } = options?.header === undefined ? { header: 'authorization', format: (value: string) => `${options?.scheme ?? 'Bearer'} ${value}` } : { header: options.header, format: Function.identity<string> };
            const resolveToken = Predicate.isString(token) ? Effect.succeed(format(token)) : Effect.map(token, format);
            return ({ next, request }) => Effect.flatMap(resolveToken, (value) => next({ ...request, headers: Headers.set(request.headers, header, value) }));
        },
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Auth };
