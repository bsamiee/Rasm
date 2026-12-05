import { Context, Effect, Function, Layer, Option, Predicate, type Scope } from 'effect';
import { Headers } from 'effect/http';
import { RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type ServerContext = Parameters<RpcMiddleware.RpcMiddleware<never, RpcError, never>>[1];

interface AuthId<I, Name extends string> extends Context.ServiceClass.Shape<Name, RpcMiddleware.RpcMiddleware<I, RpcError, never>> {
    readonly [RpcMiddleware.TypeId]: {
        readonly error: typeof RpcError;
        readonly provides: I;
        readonly requires: never;
        readonly clientError: never;
    };
}

interface AuthMiddleware<I, S, Name extends string> extends RpcMiddleware.ServiceClass<AuthId<I, Name>, Name, I, typeof RpcError, never, never, false> {
    readonly server: <R = never>(verify: (context: ServerContext) => Effect.Effect<S, RpcError, R | Scope.Scope>) => Layer.Layer<AuthId<I, Name>, never, R>;
    readonly bearer: <R = never>(verify: (token: string, context: ServerContext) => Effect.Effect<S, RpcError, R | Scope.Scope>) => Layer.Layer<AuthId<I, Name>, never, R>;
    readonly client: <R = never>(token: string | Effect.Effect<string, RpcError, R>, header?: string) => Layer.Layer<RpcMiddleware.ForClient<AuthId<I, Name>>, never, R>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const BEARER_PATTERN = /^Bearer[ \t]+(?<token>\S+)$/iu;

// --- [COMPOSITION] ---------------------------------------------------------------------

const auth = <I, S, const Name extends string>(tag: Context.Key<I, S>, id: Name): AuthMiddleware<I, S, Name> => {
    class Auth extends RpcMiddleware.Service<AuthId<I, Name>, { readonly provides: I }>()(id, { error: RpcError }) {
        static readonly server = <R = never>(verify: (context: ServerContext) => Effect.Effect<S, RpcError, R | Scope.Scope>): Layer.Layer<AuthId<I, Name>, never, R> =>
            Layer.effect(
                Auth,
                Effect.map(
                    Effect.context<R>(),
                    (captured) => (effect, context) =>
                        Effect.provideServiceEffect(
                            effect,
                            tag,
                            Effect.updateContext(verify(context), (requestContext: Context.Context<Scope.Scope>) => Context.merge(captured, requestContext)),
                        ),
                ),
            );

        static readonly bearer = <R = never>(verify: (token: string, context: ServerContext) => Effect.Effect<S, RpcError, R | Scope.Scope>) =>
            Auth.server(
                Effect.fnUntraced(function* (context) {
                    const raw = yield* Effect.fromOption(Headers.get(context.headers, 'authorization'), () => RpcError.of({ _tag: 'Unauthorized', detail: 'missing authorization header' }, context.rpc._tag));
                    const token = yield* Effect.fromOption(
                        Option.fromUndefinedOr(BEARER_PATTERN.exec(raw.trim())?.groups?.['token']),
                        () => RpcError.of({ _tag: 'Unauthorized', detail: 'invalid bearer token' }, context.rpc._tag),
                    );
                    return yield* verify(token, context);
                }),
            );

        static readonly client = <R = never>(token: string | Effect.Effect<string, RpcError, R>, header?: string): Layer.Layer<RpcMiddleware.ForClient<AuthId<I, Name>>, never, R> => {
            const key = header ?? 'authorization';
            const format = header === undefined ? (value: string) => `Bearer ${value}` : Function.identity;
            const resolveToken = Predicate.isString(token) ? Effect.succeed(format(token)) : Effect.map(token, format);
            return RpcMiddleware.layerClient(Auth, ({ next, request }) => Effect.flatMap(resolveToken, (value) => next({ ...request, headers: Headers.set(request.headers, key, value) })));
        };
    }
    return Auth;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { auth };
