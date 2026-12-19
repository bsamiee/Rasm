import { Array, Cause, Context, Effect, Function, Layer, Logger, Match, Schema, type SchemaAST, UndefinedOr } from 'effect';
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
type BaseServerOptions = NonNullable<Parameters<typeof RpcServer.layer>[1]> & { readonly discoverMethod?: boolean | undefined };
type ClientMakeOptions = Omit<NonNullable<Parameters<typeof RpcClient.make>[1]>, 'flatten'>;
type SocketClientOptions = ClientMakeOptions & NonNullable<Parameters<typeof RpcClient.layerProtocolSocket>[0]>;

// --- [MODELS] --------------------------------------------------------------------------

const DISCOVER_RPC = Rpc.make('rpc.discover', { payload: Schema.Union([Schema.Tuple([]), Schema.Record(Schema.String, Schema.Never), Schema.Void]), success: Schema.Json });
const DISCOVER_GROUP = RpcGroup.make(DISCOVER_RPC);
const encodeOpenRpc = Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown));
const decodeOpenRpc = Schema.decodeUnknownEffect(Schema.fromJsonString(Schema.Json));

// --- [OPERATIONS] ----------------------------------------------------------------------

const hasRpcError = (node: SchemaAST.AST, seen: ReadonlySet<SchemaAST.AST> = new Set()): boolean =>
    Match.value(node).pipe(
        Match.when({ _tag: 'Declaration' }, ({ run }) => run === RpcError.ast.run),
        Match.when({ _tag: 'Union' }, ({ types }) => {
            const visited = new Set(seen).add(node);
            return !seen.has(node) && types.some((member) => hasRpcError(member, visited));
        }),
        Match.when({ _tag: 'Suspend' }, ({ thunk }) => !seen.has(node) && hasRpcError(thunk(), new Set(seen).add(node))),
        Match.orElse(Function.constFalse),
    );

const splitClientOptions = <O extends ClientMakeOptions>({ spanPrefix, spanAttributes, generateRequestId, disableTracing, ...rest }: O) => [{ spanPrefix, spanAttributes, generateRequestId, disableTracing }, rest] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

class Endpoint<Rpcs extends Rpc.Any> {
    // --- [CONSTRUCTORS]

    static readonly make = <GroupRpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<GroupRpcs>, options?: EndpointOptions) => new Endpoint(group, options);

    readonly group: RpcGroup.RpcGroup<Rpcs>;
    readonly #options: Omit<EndpointOptions, 'serialization'>;
    readonly #serialization: NonNullable<EndpointOptions['serialization']>;
    #openRpc: OpenRpc.OpenRPCSpec | undefined;

    private constructor(group: RpcGroup.RpcGroup<Rpcs>, { info, servers, serialization = RpcSerialization.layerNdjson, onInvalidRequest }: EndpointOptions = {}) {
        this.group = group;
        this.#options = { info, servers, onInvalidRequest };
        this.#serialization = serialization;
    }

    // --- [SPEC]

    openRpc(): OpenRpc.OpenRPCSpec {
        return (this.#openRpc ??= this.#describe());
    }

    #describe(): OpenRpc.OpenRPCSpec {
        const { info = { title: 'RPC Endpoint', version: '0.0.0' }, servers } = this.#options;
        const spec = OpenRpc.fromRpcGroup(this.group, { info, servers });
        return Context.getOrUndefined(this.group.annotations, OpenRpc.Errors) === undefined
            ? {
                  ...spec,
                  methods: spec.methods.map((method) => {
                      const rpc = this.group.requests.get(method.name);
                      return rpc !== undefined && Context.getOrUndefined(rpc.annotations, OpenRpc.Errors) === undefined && hasRpcError(Rpc.exitSchema(rpc).error.ast) ? { ...method, errors: Array.unionWith(method.errors ?? [], RpcError.openRpcErrors, (left, right) => left.code === right.code) } : method;
                  }),
              }
            : spec;
    }

    // --- [SERVERS]

    #serveWithProtocol<Transport>(transportLayer: Layer.Layer<RpcServer.Protocol, never, Transport | RpcSerialization.RpcSerialization>, serverOptions?: BaseServerOptions): Layer.Layer<never, Cause.IllegalArgumentError, Transport | Rpc.ToHandler<Rpcs> | Rpc.Middleware<Rpcs> | Rpc.ServicesServer<Rpcs>> {
        const { discoverMethod = false, onInvalidRequest = this.#options.onInvalidRequest, ...rest } = serverOptions ?? {};
        const protocolLayer = transportLayer.pipe(Layer.provide(this.#serialization));
        const runOptions = { ...rest, onInvalidRequest };
        const discoverLayer = DISCOVER_GROUP.toLayer(
            Effect.suspend(() => encodeOpenRpc(this.openRpc())).pipe(
                Effect.flatMap(decodeOpenRpc),
                Effect.orDie,
                Effect.map((doc) => ({ [DISCOVER_RPC._tag]: Function.constant(Effect.succeed(doc)) })),
            ),
        );
        const serverLayer = discoverMethod ? RpcServer.layer(this.group.merge(DISCOVER_GROUP), runOptions).pipe(Layer.provide(discoverLayer)) : RpcServer.layer(this.group, runOptions);
        return discoverMethod && this.group.requests.has(DISCOVER_RPC._tag) ? Effect.fail(new Cause.IllegalArgumentError(`RpcGroup already defines ${DISCOVER_RPC._tag}`)).pipe(Layer.effectDiscard) : Layer.provide(serverLayer, protocolLayer);
    }

    serveHttp(serverOptions: Omit<Parameters<typeof RpcServer.layerHttp>[0], 'group'> & { readonly discoveryPath?: HttpRouter.PathInput | undefined; readonly discoverMethod?: boolean | undefined }) {
        const { path, protocol = 'http', streamBufferSize, discoveryPath, ...rest } = serverOptions;
        const transport = protocol === 'websocket' ? RpcServer.layerProtocolWebsocket({ path }) : RpcServer.layerProtocolHttp({ path, streamBufferSize });
        const rpcLayer = this.#serveWithProtocol(transport, rest);
        return UndefinedOr.match(discoveryPath, {
            onUndefined: () => rpcLayer,
            onDefined: (mount) =>
                protocol === 'websocket' && mount === path
                    ? Effect.fail(new Cause.IllegalArgumentError(`discoveryPath "${path}" collides with WebSocket GET route "${path}"`)).pipe(Layer.effectDiscard)
                    : Layer.merge(
                          rpcLayer,
                          Layer.suspend(() => HttpRouter.add('GET', mount, HttpServerResponse.jsonUnsafe(this.openRpc()))),
                      ),
        });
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
        return protocol.pipe(
            Layer.provide(this.#serialization),
            Layer.build,
            Effect.flatMap((context) => Effect.provide(RpcClient.make(this.group, makeOptions), context)),
        );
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
