import { Cause, Context, Effect, Layer, Logger, Schema, type SchemaAST, Struct } from 'effect';
import { HttpRouter, HttpServerResponse } from 'effect/http';
import { OpenRpc, Rpc, RpcClient, RpcGroup, RpcSerialization, RpcServer, RpcTest } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { RpcError } from '#/error';
import { Telemetry } from '#/middleware/telemetry';
import { Subprocess } from '#/subprocess';

// --- [TYPES] ---------------------------------------------------------------------------

interface EndpointOptions {
    readonly info?: OpenRpc.OpenRPCInfo | undefined;
    readonly servers?: readonly OpenRpc.OpenRPCServer[] | undefined;
    readonly serialization?: Layer.Layer<RpcSerialization.RpcSerialization> | undefined;
    readonly telemetry?: boolean | undefined;
    readonly onInvalidRequest?: ((invalid: RpcServer.InvalidRequest) => Effect.Effect<void>) | undefined;
}
type ServerRequirements<Rpcs extends Rpc.Any> = Rpc.ToHandler<Rpcs> | Rpc.Middleware<Rpcs> | Rpc.ServicesServer<Rpcs>;
type BaseServerOptions = NonNullable<Parameters<typeof RpcServer.layer>[1]> & {
    readonly discoverMethod?: boolean | undefined;
};
type ClientMakeOptions = Omit<NonNullable<Parameters<typeof RpcClient.make>[1]>, 'flatten'>;
type SocketClientOptions = ClientMakeOptions & NonNullable<Parameters<typeof RpcClient.layerProtocolSocket>[0]>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DISCOVER_RPC = Rpc.make('rpc.discover', {
    payload: Schema.Union([Schema.Tuple([]), Schema.Record(Schema.String, Schema.Never), Schema.Void]),
    success: Schema.Json,
});
const DISCOVER_GROUP = RpcGroup.make(DISCOVER_RPC);
const UnknownJsonString = Schema.fromJsonString(Schema.Unknown);
const JsonFromString = Schema.fromJsonString(Schema.Json);

// --- [SERVICES] ------------------------------------------------------------------------

class Endpoint<Rpcs extends Rpc.Any> {
    // --- [CONSTRUCTORS]

    static readonly make = <Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>, options?: EndpointOptions) => new Endpoint(group, options);

    readonly group: RpcGroup.RpcGroup<Rpcs>;
    readonly #info: OpenRpc.OpenRPCInfo;
    readonly #servers: readonly OpenRpc.OpenRPCServer[] | undefined;
    readonly #serialization: Layer.Layer<RpcSerialization.RpcSerialization>;
    readonly #telemetry: boolean;
    readonly #onInvalidRequest: ((invalid: RpcServer.InvalidRequest) => Effect.Effect<void>) | undefined;
    #openRpc: OpenRpc.OpenRPCSpec | undefined;

    private constructor(group: RpcGroup.RpcGroup<Rpcs>, options?: EndpointOptions) {
        this.group = group;
        this.#info = options?.info ?? { title: 'RPC Endpoint', version: '0.0.0' };
        this.#servers = options?.servers;
        this.#serialization = options?.serialization ?? RpcSerialization.layerNdjson;
        this.#telemetry = options?.telemetry ?? false;
        this.#onInvalidRequest = options?.onInvalidRequest;
    }

    // --- [SPEC]

    openRpc(): OpenRpc.OpenRPCSpec {
        if (this.#openRpc !== undefined) {
            return this.#openRpc;
        }
        const spec = OpenRpc.fromRpcGroup(this.group, { info: this.#info, servers: this.#servers });
        if (Context.getOrUndefined(this.group.annotations, OpenRpc.Errors) !== undefined) {
            this.#openRpc = spec;
            return spec;
        }
        const methods = spec.methods.map((method) => {
            const rpc = this.group.requests.get(method.name);
            if (!Rpc.isRpc(rpc) || Context.getOrUndefined(rpc.annotations, OpenRpc.Errors) !== undefined || !containsAst(Rpc.exitSchema(rpc).error.ast, RpcError.ast)) {
                return method;
            }
            const existing = method.errors ?? [];
            const existingCodes = new Set(existing.values().map(Struct.get('code')));
            return { ...method, errors: [...existing, ...RpcError.openRpcErrors.filter((error) => !existingCodes.has(error.code))] };
        });
        this.#openRpc = { ...spec, methods };
        return this.#openRpc;
    }

    // --- [SERVERS]

    #serveWithProtocol<Transport>(transportLayer: Layer.Layer<RpcServer.Protocol, never, Transport | RpcSerialization.RpcSerialization>, serverOptions?: BaseServerOptions): Layer.Layer<never, never, Transport | ServerRequirements<Rpcs>> {
        const { discoverMethod = false, onInvalidRequest = this.#onInvalidRequest, ...rest } = serverOptions ?? {};
        if (discoverMethod && this.group.requests.has(DISCOVER_RPC._tag)) {
            throw new Cause.IllegalArgumentError(`RpcGroup already defines ${DISCOVER_RPC._tag}`);
        }
        const protocolLayer = transportLayer.pipe(Layer.provide(this.#serialization));
        const runOptions = { ...rest, onInvalidRequest };
        const baseGroup = discoverMethod ? this.group.merge(DISCOVER_GROUP) : this.group;
        const servedGroup = this.#telemetry ? baseGroup.middleware(Telemetry) : baseGroup;
        const makeServer = RpcServer.make(servedGroup, runOptions).pipe(Effect.forkScoped, Layer.effectDiscard);
        const withTelemetry = this.#telemetry ? Layer.provide(makeServer, Telemetry.server) : makeServer;
        const withDiscover = discoverMethod
            ? Layer.provide(
                  withTelemetry,
                  DISCOVER_GROUP.toLayer(
                      Effect.suspend(() => Schema.encodeEffect(UnknownJsonString)(this.openRpc())).pipe(
                          Effect.flatMap(Schema.decodeEffect(JsonFromString)),
                          Effect.orDie,
                          Effect.map((doc) => ({ 'rpc.discover': () => Effect.succeed(doc) })),
                      ),
                  ),
              )
            : withTelemetry;
        return Layer.provide(withDiscover, protocolLayer);
    }

    serveHttp(
        serverOptions: Omit<Parameters<typeof RpcServer.layerHttp>[0], 'group'> & {
            readonly discoveryPath?: HttpRouter.PathInput | undefined;
            readonly discoverMethod?: boolean | undefined;
        },
    ) {
        const { path, protocol = 'http', streamBufferSize, discoveryPath, ...rest } = serverOptions;
        if (discoveryPath !== undefined && protocol === 'websocket' && discoveryPath === path) {
            throw new Cause.IllegalArgumentError(`discoveryPath "${discoveryPath}" collides with WebSocket GET route "${path}"`);
        }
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

    #makeClient<E, R>(protocol: Layer.Layer<RpcClient.Protocol, E, R>, makeOptions: ClientMakeOptions) {
        return Effect.gen({ self: this }, function* () {
            const context = yield* Layer.build(protocol);
            const client = yield* RpcClient.make(this.group, makeOptions).pipe(Effect.provide(context));
            return this.#telemetry ? Telemetry.wrapClient(client) : client;
        });
    }

    clientHttp(url: string, clientOptions?: ClientMakeOptions & Omit<Parameters<typeof RpcClient.layerProtocolHttp>[0], 'url'>) {
        const [makeOptions, httpOptions] = splitClientOptions(clientOptions ?? {});
        return this.#makeClient(RpcClient.layerProtocolHttp({ url, ...httpOptions }).pipe(Layer.provide(this.#serialization)), makeOptions);
    }

    clientWebSocket(url: Parameters<typeof Socket.layerWebSocket>[0], clientOptions?: SocketClientOptions & NonNullable<Parameters<typeof Socket.layerWebSocket>[1]>) {
        const [makeOptions, { openTimeout, protocols, headers, highWaterMark, ...socketProtocol }] = splitClientOptions(clientOptions ?? {});
        const protocol = RpcClient.layerProtocolSocket(socketProtocol).pipe(Layer.provide(Socket.layerWebSocket(url, { openTimeout, protocols, headers, highWaterMark })), Layer.provide(this.#serialization));
        return this.#makeClient(protocol, makeOptions);
    }

    clientSocket(clientOptions?: SocketClientOptions) {
        const [makeOptions, socketProtocol] = splitClientOptions(clientOptions ?? {});
        return this.#makeClient(RpcClient.layerProtocolSocket(socketProtocol).pipe(Layer.provide(this.#serialization)), makeOptions);
    }

    clientSubprocess<E, R>(spawn: Parameters<typeof Subprocess.layerProtocol<E, R>>[0], clientOptions?: ClientMakeOptions & NonNullable<Parameters<typeof Subprocess.layerProtocol>[1]>) {
        const [makeOptions, subprocessProtocol] = splitClientOptions(clientOptions ?? {});
        return this.#makeClient(Subprocess.layerProtocol(spawn, subprocessProtocol).pipe(Layer.provide(this.#serialization)), makeOptions);
    }

    testClient(clientOptions?: Omit<NonNullable<Parameters<typeof RpcTest.makeClient>[1]>, 'flatten'>): Effect.Effect<RpcClient.RpcClient<Rpcs>, never, Parameters<typeof RpcTest.makeClient<Rpcs>>[0] extends RpcGroup.RpcGroup<infer G> ? Effect.Services<ReturnType<typeof RpcTest.makeClient<G, false>>> : never> {
        if (!this.#telemetry) {
            return RpcTest.makeClient(this.group, clientOptions);
        }
        return RpcTest.makeClient(this.group.middleware(Telemetry), clientOptions).pipe(Effect.provide(Telemetry.server), Effect.map(Telemetry.wrapClient));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const containsAst = (node: SchemaAST.AST, target: SchemaAST.AST, seen = new Set<SchemaAST.AST>()): boolean => {
    if (node === target) {
        return true;
    }
    if (seen.has(node)) {
        return false;
    }
    seen.add(node);
    if (node._tag === 'Union') {
        return node.types.some((member) => containsAst(member, target, seen));
    }
    return node._tag === 'Suspend' && containsAst(node.thunk(), target, seen);
};

const splitClientOptions = <O extends ClientMakeOptions>({ spanPrefix, spanAttributes, generateRequestId, disableTracing, ...rest }: O) => [{ spanPrefix, spanAttributes, generateRequestId, disableTracing }, rest] as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Endpoint };
