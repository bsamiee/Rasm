import { Context, Effect, Layer, Option, Redacted, type Scope, String } from 'effect';
import { Headers } from 'effect/http';
import { RpcMiddleware } from 'effect/rpc';
import { RpcError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const CREDENTIAL = /^[\t ]*(?:(?<scheme>[\u{21}-\u{7E}]+)[\t ]+)?(?<token>[\u{21}-\u{7E}]+)[\t ]*$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type AnyId<I> = RpcMiddleware.ServiceClass<never, string, I, typeof RpcError.JsonRpc, never, never, false> extends abstract new (_: never) => infer Id ? Id : never;
type Request = Parameters<RpcMiddleware.RpcMiddleware<never, RpcError, never>>[1];

interface AuthenticationOptions<I, S> {
    readonly provides: Context.Key<I, S>;
    readonly credential?: { readonly header?: string | undefined; readonly scheme?: string | undefined } | undefined;
}

interface AuthenticationClass<Self, Id extends string, I, S> extends RpcMiddleware.ServiceClass<Self, Id, I, typeof RpcError.JsonRpc, never, never, false> {
    readonly layer: <R = never>(verify: (credential: Redacted.Redacted, request: Request) => Effect.Effect<S, RpcError, R | Scope.Scope>) => Layer.Layer<Self, never, R>;
    readonly layerRequest: <R = never>(verify: (request: Request) => Effect.Effect<S, RpcError, R | Scope.Scope>) => Layer.Layer<Self, never, R>;
    readonly layerClient: <R = never>(credential: Redacted.Redacted | Effect.Effect<Redacted.Redacted, RpcError, R>) => Layer.Layer<RpcMiddleware.ForClient<Self>, never, R>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

function Authentication<Self>(): <const Id extends string, I, S>(id: Id, options: AuthenticationOptions<I, S>) => AuthenticationClass<Self, Id, I, S>;
function Authentication(): unknown {
    return <I, S>(id: string, { provides, credential: { header = 'authorization', ...schemeOptions } = {} }: AuthenticationOptions<I, S>) => {
        const { scheme = header === 'authorization' ? 'Bearer' : '' } = schemeOptions;
        const middleware = RpcMiddleware.Service<AnyId<I>, { readonly provides: I }>()(id, { error: RpcError.JsonRpc });
        const layerRequest = <R = never>(verify: (request: Request) => Effect.Effect<S, RpcError, R | Scope.Scope>) =>
            Effect.context<R>().pipe(
                Effect.map((services) =>
                    middleware.of((effect, request) =>
                        Effect.provideServiceEffect(
                            effect,
                            provides,
                            Effect.updateContext(verify(request), (context: Context.Context<Scope.Scope>) => Context.merge(services, context)),
                        ),
                    ),
                ),
                Layer.effect(middleware),
            );
        return Object.assign(middleware, {
            layerRequest,
            layer: <R = never>(verify: (credential: Redacted.Redacted, request: Request) => Effect.Effect<S, RpcError, R | Scope.Scope>) =>
                layerRequest(
                    Effect.fnUntraced(function* (request) {
                        const refuse = (detail: string) => () => RpcError.of({ _tag: 'Unauthorized', detail }, request.rpc._tag);
                        const credentialHeader = yield* Effect.fromOption(Headers.get(request.headers, header), refuse(`missing ${header} header`));
                        const { token } = yield* Option.fromUndefinedOr(CREDENTIAL.exec(credentialHeader)?.groups).pipe(
                            Option.filter((groups) => String.toLowerCase(groups['scheme'] ?? '') === String.toLowerCase(scheme)),
                            Effect.fromOption(refuse(`invalid ${header} header`)),
                        );
                        return yield* verify(Redacted.make(`${token}`), request);
                    }),
                ),
            layerClient: <R = never>(credential: Redacted.Redacted | Effect.Effect<Redacted.Redacted, RpcError, R>) =>
                RpcMiddleware.layerClient(middleware, ({ next, request }) => Effect.flatMap(Redacted.isRedacted(credential) ? Effect.succeed(credential) : credential, (token) => next({ ...request, headers: Headers.set(request.headers, header, `${scheme} ${Redacted.value(token)}`.trimStart()) }))),
        });
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Authentication };
