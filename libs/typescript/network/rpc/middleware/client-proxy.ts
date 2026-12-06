import { Effect, Option, Predicate, Schema, Stream } from 'effect';
import { Headers } from 'effect/http';
import type { Rpc, RpcClient, RpcSchema } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

type StreamBranch<Out, EAdd> = Out extends Stream.Stream<infer A, infer E, infer R> ? Stream.Stream<A, E | EAdd, R> : never;
type EffectBranch<Out, EAdd> = Out extends Effect.Effect<infer A, infer E, infer R> ? Effect.Effect<A, E | EAdd, R> : never;
type VoidEffectBranch<Out, EAdd> = Out extends Effect.Effect<infer _A, infer E, infer R> ? Effect.Effect<void, E | EAdd, R> : never;
type StreamCallOptions<AsQueue extends boolean> = RpcClient.RpcClient.Options<Rpc.Rpc<'', Schema.Void, RpcSchema.Stream<Schema.Void, Schema.Never>>, AsQueue, false>;
type UnaryCallOptions<Discard> = RpcClient.RpcClient.Options<Rpc.Rpc<'', Schema.Void, Schema.Void>, false, Discard>;
type OutWithError<Out, EAdd> = Out extends Stream.Stream<infer A, infer E, infer R> ? Stream.Stream<A, E | EAdd, R> : Out extends Effect.Effect<infer A, infer E, infer R> ? Effect.Effect<A, E | EAdd, R> : Out;
type FallbackMethodError<F, EAdd> = F extends (...args: infer Args) => infer Out ? ([StreamBranch<Out, EAdd> | EffectBranch<Out, EAdd>] extends [never] ? F : (...args: Args) => OutWithError<Out, EAdd>) : F;
type WithMethodError<F, EAdd> = F extends (input: infer Input, options?: infer Options) => infer Out
    ? [StreamBranch<Out, EAdd>] extends [never]
        ? [Exclude<Options, undefined>] extends [UnaryCallOptions<unknown>]
            ? [UnaryCallOptions<false>] extends [Exclude<Options, undefined>]
                ? [keyof UnaryCallOptions<false>] extends [keyof Exclude<Options, undefined>]
                    ? <const Discard = false>(input: Input, options?: UnaryCallOptions<Discard>) => Discard extends true ? VoidEffectBranch<Out, EAdd> : EffectBranch<Out, EAdd>
                    : FallbackMethodError<F, EAdd>
                : FallbackMethodError<F, EAdd>
            : FallbackMethodError<F, EAdd>
        : [EffectBranch<Out, EAdd>] extends [never]
          ? FallbackMethodError<F, EAdd>
          : [Exclude<Options, undefined>] extends [StreamCallOptions<boolean>]
            ? [StreamCallOptions<false>] extends [Exclude<Options, undefined>]
                ? [keyof StreamCallOptions<false>] extends [keyof Exclude<Options, undefined>]
                    ? <const AsQueue extends boolean = false>(input: Input, options?: StreamCallOptions<AsQueue>) => AsQueue extends true ? EffectBranch<Out, EAdd> : StreamBranch<Out, EAdd>
                    : FallbackMethodError<F, EAdd>
                : FallbackMethodError<F, EAdd>
            : FallbackMethodError<F, EAdd>
    : FallbackMethodError<F, EAdd>;

type ClientProxy<C, EAdd> = { readonly [K in keyof C]: WithMethodError<C[K], EAdd> };

interface ClientInterceptor<EAdd = never> {
    readonly stripHeader?: string | undefined;
    readonly onEffect: <A, E, R>(method: string, effect: Effect.Effect<A, E, R>, headers: Headers.Headers | undefined) => Effect.Effect<A, E | EAdd, R>;
    readonly onStream?: <A, E, R>(method: string, stream: Stream.Stream<A, E, R>, headers: Headers.Headers | undefined) => Stream.Stream<A, E | EAdd, R>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeHeaderInput = Schema.decodeUnknownOption(Schema.Union([Schema.Array(Schema.Tuple([Schema.String, Schema.String])), Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Array(Schema.String), Schema.Undefined]))]));

const isClientEffect = (value: unknown): value is Effect.Effect<unknown, never> => Effect.isEffect(value);
const isClientStream = (value: unknown): value is Stream.Stream<unknown, never> => Stream.isStream(value);

const extractCallHeaders = (args: readonly unknown[], stripHeader: string | undefined): { readonly headers: Headers.Headers | undefined; readonly callArgs: readonly unknown[] } => {
    const [first, options, ...rest] = args;
    if (stripHeader === undefined || !Predicate.isObject(options) || !Predicate.hasProperty(options, 'headers')) {
        return { headers: undefined, callArgs: args };
    }
    const rawHeaders = options.headers;
    if (Headers.isHeaders(rawHeaders)) {
        const nextHeaders = Headers.has(rawHeaders, stripHeader) ? Headers.remove(rawHeaders, stripHeader) : rawHeaders;
        return { headers: rawHeaders, callArgs: nextHeaders === rawHeaders ? args : [first, { ...options, headers: nextHeaders }, ...rest] };
    }
    const input = Predicate.isIterable(rawHeaders) ? [...rawHeaders] : rawHeaders;
    const headers = decodeHeaderInput(input).pipe(Option.map(Headers.fromInput), Option.getOrUndefined);
    if (headers === undefined) {
        return { headers: undefined, callArgs: args };
    }
    const nextHeaders = Headers.has(headers, stripHeader) ? Headers.remove(headers, stripHeader) : headers;
    return { headers, callArgs: [first, { ...options, headers: nextHeaders }, ...rest] };
};

function ClientProxy<C extends object, EAdd = never>(client: C, interceptor: ClientInterceptor<EAdd>): [EAdd] extends [never] ? C : ClientProxy<C, EAdd>;
function ClientProxy(client: object, interceptor: ClientInterceptor): object {
    const cache = new Map<string, (...args: readonly unknown[]) => unknown>();
    return new Proxy(client, {
        get(target, property, receiver) {
            const raw: unknown = Reflect.get(target, property, receiver);
            if (!Predicate.isString(property) || property in Object.prototype || !Predicate.isFunction(raw)) {
                return raw;
            }
            return cache.getOrInsertComputed(property, () => (...args: readonly unknown[]) => {
                const { headers, callArgs } = extractCallHeaders(args, interceptor.stripHeader);
                const result: unknown = Reflect.apply(raw, target, callArgs);
                if (isClientEffect(result)) {
                    return interceptor.onEffect(property, result, headers);
                }
                return interceptor.onStream !== undefined && isClientStream(result) ? interceptor.onStream(property, result, headers) : result;
            });
        },
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ClientProxy };
