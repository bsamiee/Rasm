import { Effect, Option, Predicate, Schema, Stream } from 'effect';
import { Headers } from 'effect/http';
import type { Rpc, RpcClient, RpcSchema } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

type StreamBranch<Out, EAdd> = Out extends Stream.Stream<infer A, infer E, infer R> ? Stream.Stream<A, E | EAdd, R> : never;
type EffectBranch<Out, EAdd> = Out extends Effect.Effect<infer A, infer E, infer R> ? Effect.Effect<A, E | EAdd, R> : never;
type VoidEffectBranch<Out, EAdd> = Out extends Effect.Effect<infer _A, infer E, infer R> ? Effect.Effect<void, E | EAdd, R> : never;
type StreamCallOptions<AsQueue extends boolean> = RpcClient.RpcClient.Options<Rpc.Rpc<'', Schema.Void, RpcSchema.Stream<Schema.Void, Schema.Never>>, AsQueue, false>;
type UnaryCallOptions<Discard> = RpcClient.RpcClient.Options<Rpc.Rpc<'', Schema.Void, Schema.Void>, false, Discard>;
type WithMethodError<F, EAdd> = F extends (input: infer Input, options?: infer _Options) => infer Out
    ? [StreamBranch<Out, EAdd>] extends [never]
        ? <const Discard = false>(input: Input, options?: UnaryCallOptions<Discard>) => Discard extends true ? VoidEffectBranch<Out, EAdd> : EffectBranch<Out, EAdd>
        : <const AsQueue extends boolean = false>(input: Input, options?: StreamCallOptions<AsQueue>) => AsQueue extends true ? EffectBranch<Out, EAdd> : StreamBranch<Out, EAdd>
    : F;

interface ClientInterceptor {
    readonly stripHeader?: string | undefined;
    readonly onEffect: <A, E, R>(method: string, effect: Effect.Effect<A, E, R>, headers: Headers.Headers | undefined) => Effect.Effect<A, E | never, R>;
    readonly onStream?: <A, E, R>(method: string, stream: Stream.Stream<A, E, R>, headers: Headers.Headers | undefined) => Stream.Stream<A, E | never, R>;
}

declare namespace wrapRpcClient {
    export type Wrapped<C, EAdd> = C extends RpcClient.RpcClient<infer Rpcs, infer E> ? RpcClient.RpcClient<Rpcs, E | EAdd> : { readonly [K in keyof C]: WithMethodError<C[K], EAdd> };
}

// --- [MODELS] --------------------------------------------------------------------------

const decodeHeaderInput = Schema.decodeUnknownOption(Schema.Union([Schema.Array(Schema.Tuple([Schema.String, Schema.String])), Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Array(Schema.String), Schema.Undefined]))]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readHeaders = (options: unknown): Headers.Headers | undefined => {
    if (!Predicate.hasProperty(options, 'headers')) {
        return undefined;
    }
    if (Headers.isHeaders(options.headers)) {
        return options.headers;
    }
    const input = Predicate.isIterable(options.headers) ? [...options.headers] : options.headers;
    return Option.getOrUndefined(Option.map(decodeHeaderInput(input), Headers.fromInput));
};

function wrapRpcClient<C extends object, EAdd = never>(
    client: C,
    interceptor: {
        readonly stripHeader?: string | undefined;
        readonly onEffect: <A, E, R>(method: string, effect: Effect.Effect<A, E, R>, headers: Headers.Headers | undefined) => Effect.Effect<A, E | EAdd, R>;
        readonly onStream?: <A, E, R>(method: string, stream: Stream.Stream<A, E, R>, headers: Headers.Headers | undefined) => Stream.Stream<A, E | EAdd, R>;
    },
): [EAdd] extends [never] ? C : wrapRpcClient.Wrapped<C, EAdd>;
function wrapRpcClient(client: object, interceptor: ClientInterceptor): object {
    const cache = new Map<string, (...args: readonly unknown[]) => unknown>();
    return new Proxy(client, {
        get(target, property, receiver) {
            const raw: unknown = Reflect.get(target, property, receiver);
            if (!Predicate.isString(property) || !Predicate.isFunction(raw)) {
                return raw;
            }
            return cache.getOrInsertComputed(property, () => (...args: readonly unknown[]) => {
                const headers = readHeaders(args[1]);
                const callArgs = interceptor.stripHeader !== undefined && headers !== undefined && Headers.has(headers, interceptor.stripHeader) && Predicate.isObject(args[1]) ? [args[0], { ...args[1], headers: Headers.remove(headers, interceptor.stripHeader) }, ...args.slice(2)] : args;
                const result: unknown = Reflect.apply(raw, target, callArgs);
                if (Effect.isEffect(result)) {
                    return interceptor.onEffect(property, result, headers);
                }
                return interceptor.onStream !== undefined && Stream.isStream(result) ? interceptor.onStream(property, result, headers) : result;
            });
        },
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { wrapRpcClient };
