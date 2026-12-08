import { Array, Cause, Context, Effect, Function, Layer, Logger, Match, Option, Result, Schema, type SchemaAST } from 'effect';
import { HttpRouter, HttpServerResponse } from 'effect/http';
import { OpenRpc, Rpc, RpcClient, RpcGroup, RpcSerialization, RpcServer } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { RpcError } from '#/errors';
import { Subprocess } from '#/transport/subprocess';

// --- [TYPES] ---------------------------------------------------------------------------

interface EndpointOptions {
    readonly info?: OpenRpc.OpenRPCInfo | undefined;
    readonly servers?: readonly OpenRpc.OpenRPCServer[] | undefined;
    readonly serialization?: Layer.Layer<RpcSerialization.RpcSerialization> | undefined;
    readonly onInvalidRequest?: ((invalid: RpcServer.InvalidRequest) => Effect.Effect<void>) | undefined;
}
type BaseServerOptions = NonNullable<Parameters<typeof RpcServer.layer>[1]> & {
    readonly discoverMethod?: boolean | undefined;
};
type ClientMakeOptions = Omit<NonNullable<Parameters<typeof RpcClient.make>[1]>, 'flatten'>;
type SocketClientOptions = ClientMakeOptions & NonNullable<Parameters<typeof RpcClient.layerProtocolSocket>[0]>;

// --- [MODELS] --------------------------------------------------------------------------

const DISCOVER_RPC = Rpc.make('rpc.discover', {
    payload: Schema.Union([Schema.Tuple([]), Schema.Record(Schema.String, Schema.Never), Schema.Void]),
    success: Schema.Json,
});
const DISCOVER_GROUP = RpcGroup.make(DISCOVER_RPC);
const UnknownJsonString = Schema.fromJsonString(Schema.Unknown);
const JsonFromString = Schema.fromJsonString(Schema.Json);

// --- [OPERATIONS] ----------------------------------------------------------------------

const assertValid = (ok: boolean, message: () => string): void => {
    Result.getOrThrow(ok ? Result.void : Result.fail(new Cause.IllegalArgumentError(message())));
};

const hasRpcError = (node: SchemaAST.AST, seen: ReadonlySet<SchemaAST.AST> = new Set()): boolean =>
    node === RpcError.ast ||
    (node._tag === 'Declaration' && node.run === RpcError.ast.run) ||
    (!seen.has(node) &&
        Match.value(node).pipe(
            Match.when({ _tag: 'Union' }, ({ types }) => types.some((member) => hasRpcError(member, seen.union(new Set([node]))))),
            Match.when({ _tag: 'Suspend' }, ({ thunk }) => hasRpcError(thunk(), seen.union(new Set([node])))),
            Match.orElse(Function.constFalse),
        ));

const splitClientOptions = <O extends ClientMakeOptions>({ spanPrefix, spanAttributes, generateRequestId, disableTracing, ...rest }: O) => [{ spanPrefix, spanAttributes, generateRequestId, disableTracing }, rest] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

class Endpoint<Rpcs extends Rpc.Any> {
    // --- [CONSTRUCTORS]

    static readonly make = <GroupRpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<GroupRpcs>, options?: EndpointOptions) => new Endpoint(group, options);

    readonly group: RpcGroup.RpcGroup<Rpcs>;
    readonly #info: OpenRpc.OpenRPCInfo;
    readonly #servers: readonly OpenRpc.OpenRPCServer[] | undefined;
    readonly #serialization: Layer.Layer<RpcSerialization.RpcSerialization>;
    readonly #onInvalidRequest: ((invalid: RpcServer.InvalidRequest) => Effect.Effect<void>) | undefined;
    #openRpc: OpenRpc.OpenRPCSpec | undefined;

    private constructor(group: RpcGroup.RpcGroup<Rpcs>, options?: EndpointOptions) {
        this.group = group;
        this.#info = options?.info ?? { title: 'RPC Endpoint', version: '0.0.0' };
        this.#servers = options?.servers;
        this.#serialization = options?.serialization ?? RpcSerialization.layerNdjson;
        this.#onInvalidRequest = options?.onInvalidRequest;
    }

    // --- [SPEC]

    openRpc(): OpenRpc.OpenRPCSpec {
        return Option.fromUndefinedOr(this.#openRpc).pipe(
            Option.getOrElse(() => {
                const spec = OpenRpc.fromRpcGroup(this.group, { info: this.#info, servers: this.#servers });
                const resolved =
                    Context.getOrUndefined(this.group.annotations, OpenRpc.Errors) === undefined
                        ? {
                              ...spec,
                              methods: spec.methods.map((method) =>
                                  Option.fromUndefinedOr(this.group.requests.get(method.name)).pipe(
                                      Option.filter((rpc) => Context.getOrUndefined(rpc.annotations, OpenRpc.Errors) === undefined && hasRpcError(Rpc.exitSchema(rpc).error.ast)),
                                      Option.match({ onNone: () => method, onSome: () => ({ ...method, errors: Array.unionWith(method.errors ?? [], RpcError.openRpcErrors, (left, right) => left.code === right.code) }) }),
                                  ),
                              ),
                          }
                        : spec;
                this.#openRpc = resolved;
                return resolved;
            }),
        );
    }

    // --- [SERVERS]

    #serveWithProtocol<Transport>(transportLayer: Layer.Layer<RpcServer.Protocol, never, Transport | RpcSerialization.RpcSerialization>, serverOptions?: BaseServerOptions): Layer.Layer<never, never, Transport | Rpc.ToHandler<Rpcs> | Rpc.Middleware<Rpcs> | Rpc.ServicesServer<Rpcs>> {
        const { discoverMethod = false, onInvalidRequest = this.#onInvalidRequest, ...rest } = serverOptions ?? {};
        assertValid(!(discoverMethod && this.group.requests.has(DISCOVER_RPC._tag)), () => `RpcGroup already defines ${DISCOVER_RPC._tag}`);
        const protocolLayer = transportLayer.pipe(Layer.provide(this.#serialization));
        const runOptions = { ...rest, onInvalidRequest };
        const discoverLayer = DISCOVER_GROUP.toLayer(
            Effect.sync(() => this.openRpc()).pipe(
                Effect.flatMap(Schema.encodeEffect(UnknownJsonString)),
                Effect.flatMap(Schema.decodeEffect(JsonFromString)),
                Effect.orDie,
                Effect.map((doc) => ({ [DISCOVER_RPC._tag]: Function.constant(Effect.succeed(doc)) })),
            ),
        );
        const serverLayer = discoverMethod ? RpcServer.make(this.group.merge(DISCOVER_GROUP), runOptions).pipe(Effect.forkScoped, Layer.effectDiscard, Layer.provide(discoverLayer)) : RpcServer.make(this.group, runOptions).pipe(Effect.forkScoped, Layer.effectDiscard);
        return Layer.provide(serverLayer, protocolLayer);
    }

    serveHttp(
        serverOptions: Omit<Parameters<typeof RpcServer.layerHttp>[0], 'group'> & {
            readonly discoveryPath?: HttpRouter.PathInput | undefined;
            readonly discoverMethod?: boolean | undefined;
        },
    ) {
        const { path, protocol = 'http', streamBufferSize, discoveryPath, ...rest } = serverOptions;
        assertValid(discoveryPath === undefined || protocol !== 'websocket' || discoveryPath !== path, () => `discoveryPath "${path}" collides with WebSocket GET route "${path}"`);
        const transport = protocol === 'websocket' ? RpcServer.layerProtocolWebsocket({ path }) : RpcServer.layerProtocolHttp({ path, streamBufferSize });
        const rpcLayer = this.#serveWithProtocol(transport, rest);
        return discoveryPath === undefined
            ? rpcLayer
            : Layer.merge(
                  rpcLayer,
                  Layer.suspend(() => HttpRouter.add('GET', discoveryPath, HttpServerResponse.jsonUnsafe(this.openRpc()))),
              );
    }

    serveSocket(serverOptions?: BaseServerOptions) {
        return this.#serveWithProtocol(RpcServer.layerProtocolSocketServer, serverOptions);
    }

    serveStdio(serverOptions?: BaseServerOptions & NonNullable<Parameters<typeof RpcServer.layerProtocolStdio>[0]>) {
        const { onStdinEnd, ...rest } = serverOptions ?? {};
        return this.#serveWithProtocol(RpcServer.layerProtocolStdio({ onStdinEnd }), rest).pipe(Layer.provideMerge(Layer.succeed(Logger.LogToStderr)(true)));
    }

    // --- [CLIENTS]

    #makeClient<E, R>(protocol: Layer.Layer<RpcClient.Protocol, E, R | RpcSerialization.RpcSerialization>, makeOptions: ClientMakeOptions) {
        return Effect.gen({ self: this }, function* () {
            const context = yield* protocol.pipe(Layer.provide(this.#serialization), Layer.build);
            return yield* RpcClient.make(this.group, makeOptions).pipe(Effect.provide(context));
        });
    }

    clientHttp(url: string, clientOptions?: ClientMakeOptions & Omit<Parameters<typeof RpcClient.layerProtocolHttp>[0], 'url'>) {
        const [makeOptions, httpOptions] = splitClientOptions(clientOptions ?? {});
        return this.#makeClient(RpcClient.layerProtocolHttp({ url, ...httpOptions }), makeOptions);
    }

    clientWebSocket(url: Parameters<typeof Socket.layerWebSocket>[0], clientOptions?: SocketClientOptions & NonNullable<Parameters<typeof Socket.layerWebSocket>[1]>) {
        const [makeOptions, { openTimeout, protocols, headers, highWaterMark, ...socketProtocol }] = splitClientOptions(clientOptions ?? {});
        const protocol = RpcClient.layerProtocolSocket(socketProtocol).pipe(Layer.provide(Socket.layerWebSocket(url, { openTimeout, protocols, headers, highWaterMark })));
        return this.#makeClient(protocol, makeOptions);
    }

    clientSocket(clientOptions?: SocketClientOptions) {
        const [makeOptions, socketProtocol] = splitClientOptions(clientOptions ?? {});
        return this.#makeClient(RpcClient.layerProtocolSocket(socketProtocol), makeOptions);
    }

    clientSubprocess<E, R>(spawn: Parameters<typeof Subprocess.layerProtocol<E, R>>[0], clientOptions?: ClientMakeOptions & NonNullable<Parameters<typeof Subprocess.layerProtocol>[1]>) {
        const [makeOptions, subprocessProtocol] = splitClientOptions(clientOptions ?? {});
        return this.#makeClient(Subprocess.layerProtocol(spawn, subprocessProtocol), makeOptions);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Endpoint };
