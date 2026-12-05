import { Cause, Context, Effect, Function, Layer, Logger, Schema, type SchemaAST, Struct } from 'effect';
import { HttpRouter, HttpServerResponse } from 'effect/http';
import { OpenRpc, Rpc, RpcClient, RpcGroup, RpcSerialization, RpcServer, RpcTest } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { RpcError } from '#/error';
import { Middleware } from '#/middleware';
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const isRpcWithProps = (value: unknown): value is Rpc.AnyWithProps => Rpc.isRpc(value) && Schema.isSchema(value.payloadSchema) && Schema.isSchema(value.successSchema) && Schema.isSchema(value.errorSchema);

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

// --- [COMPOSITION] ---------------------------------------------------------------------

const make = <Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>, options?: EndpointOptions) => {
    const info = options?.info ?? { title: 'RPC Endpoint', version: '0.0.0' };
    const servers = options?.servers;
    const serialization = options?.serialization ?? RpcSerialization.layerNdjson;
    const telemetry = options?.telemetry ?? false;
    const defaultOnInvalidRequest = options?.onInvalidRequest;
    const preInstrumented = telemetry
        ? new Set(
              group.requests
                  .entries()
                  .filter(([, rpc]) => isRpcWithProps(rpc) && rpc.middlewares.values().some((middleware) => middleware.key === Middleware.Telemetry.key))
                  .map(([tag]) => tag),
          )
        : undefined;
    const telemetryOnRequest = preInstrumented === undefined ? undefined : <X, E, R>(effect: Effect.Effect<X, E, R>, request: { readonly tag: string }): Effect.Effect<X, E, R> => (preInstrumented.has(request.tag) ? effect : Middleware.Telemetry.onRequest(effect, request));
    let cachedDoc: OpenRpc.OpenRPCSpec | null = null;

    const openRpc = (): OpenRpc.OpenRPCSpec => {
        if (cachedDoc !== null) {
            return cachedDoc;
        }
        const spec = OpenRpc.fromRpcGroup(group, { info, servers });
        if (Context.getOrUndefined(group.annotations, OpenRpc.Errors) !== undefined) {
            cachedDoc = spec;
            return spec;
        }
        const methods = spec.methods.map((method) => {
            const rpc = group.requests.get(method.name);
            if (!isRpcWithProps(rpc) || Context.getOrUndefined(rpc.annotations, OpenRpc.Errors) !== undefined || !containsAst(Rpc.exitSchema(rpc).error.ast, RpcError.ast)) {
                return method;
            }
            const existing = method.errors ?? [];
            const existingCodes = new Set(existing.values().map(Struct.get('code')));
            return { ...method, errors: [...existing, ...RpcError.openRpcErrors.filter((error) => !existingCodes.has(error.code))] };
        });
        cachedDoc = { ...spec, methods };
        return cachedDoc;
    };

    const serveWithProtocol = <Transport>(transportLayer: Layer.Layer<RpcServer.Protocol, never, Transport | RpcSerialization.RpcSerialization>, serverOptions?: BaseServerOptions): Layer.Layer<never, never, Transport | ServerRequirements<Rpcs>> => {
        const { discoverMethod = false, onInvalidRequest = defaultOnInvalidRequest, ...rest } = serverOptions ?? {};
        if (discoverMethod && group.requests.has(DISCOVER_RPC._tag)) {
            throw new Cause.IllegalArgumentError(`RpcGroup already defines ${DISCOVER_RPC._tag}`);
        }
        const protocolLayer = transportLayer.pipe(Layer.provide(serialization));
        const runOptions = { ...rest, onInvalidRequest, onRequest: telemetryOnRequest };
        const serverLayer = discoverMethod
            ? RpcServer.make(group.merge(DISCOVER_GROUP), runOptions).pipe(
                  Effect.forkScoped,
                  Layer.effectDiscard,
                  Layer.provide(
                      DISCOVER_GROUP.toLayer(
                          Effect.suspend(() => Schema.encodeEffect(UnknownJsonString)(openRpc())).pipe(
                              Effect.flatMap(Schema.decodeEffect(JsonFromString)),
                              Effect.orDie,
                              Effect.map((doc) => ({ 'rpc.discover': () => Effect.succeed(doc) })),
                          ),
                      ),
                  ),
              )
            : RpcServer.make(group, runOptions).pipe(Effect.forkScoped, Layer.effectDiscard);
        return serverLayer.pipe(Layer.provide(protocolLayer));
    };

    const makeClient = Effect.fnUntraced(function* <E, R>(protocol: Layer.Layer<RpcClient.Protocol, E, R>, makeOptions: ClientMakeOptions) {
        const context = yield* Layer.build(protocol);
        const client = yield* RpcClient.make(group, makeOptions).pipe(Effect.provide(context));
        return telemetry ? Middleware.Telemetry.wrapClient(client) : client;
    });

    const serveHttp = (
        serverOptions: Omit<Parameters<typeof RpcServer.layerHttp>[0], 'group'> & {
            readonly discoveryPath?: HttpRouter.PathInput | undefined;
            readonly discoverMethod?: boolean | undefined;
        },
    ) => {
        const { path, protocol = 'http', streamBufferSize, discoveryPath, ...rest } = serverOptions;
        if (discoveryPath !== undefined && protocol === 'websocket' && discoveryPath === path) {
            throw new Cause.IllegalArgumentError(`discoveryPath "${discoveryPath}" collides with WebSocket GET route "${path}"`);
        }
        const transport = protocol === 'websocket' ? RpcServer.layerProtocolWebsocket({ path }) : RpcServer.layerProtocolHttp({ path, streamBufferSize });
        const rpcLayer = serveWithProtocol(transport, rest);
        return discoveryPath === undefined
            ? rpcLayer
            : Layer.merge(
                  rpcLayer,
                  HttpRouter.use((router) => router.add('GET', discoveryPath, HttpServerResponse.jsonUnsafe(openRpc()))),
              );
    };

    const serveSocket = (serverOptions?: BaseServerOptions) => serveWithProtocol(RpcServer.layerProtocolSocketServer, serverOptions);

    const serveStdio = (serverOptions?: BaseServerOptions & NonNullable<Parameters<typeof RpcServer.layerProtocolStdio>[0]>) => {
        const { onStdinEnd, ...rest } = serverOptions ?? {};
        return serveWithProtocol(RpcServer.layerProtocolStdio({ onStdinEnd }), rest).pipe(Layer.provideMerge(Layer.succeed(Logger.LogToStderr)(true)));
    };

    const clientHttp = (url: string, clientOptions?: ClientMakeOptions & Omit<Parameters<typeof RpcClient.layerProtocolHttp>[0], 'url'>) => {
        const [makeOptions, httpOptions] = splitClientOptions(clientOptions ?? {});
        return makeClient(RpcClient.layerProtocolHttp({ url, ...httpOptions }).pipe(Layer.provide(serialization)), makeOptions);
    };

    const clientWebSocket = (url: Parameters<typeof Socket.layerWebSocket>[0], clientOptions?: SocketClientOptions & NonNullable<Parameters<typeof Socket.layerWebSocket>[1]>) => {
        const [makeOptions, { openTimeout, protocols, headers, highWaterMark, ...socketProtocol }] = splitClientOptions(clientOptions ?? {});
        const protocol = RpcClient.layerProtocolSocket(socketProtocol).pipe(Layer.provide(Socket.layerWebSocket(url, { openTimeout, protocols, headers, highWaterMark })), Layer.provide(serialization));
        return makeClient(protocol, makeOptions);
    };

    const clientSocket = (clientOptions?: SocketClientOptions) => {
        const [makeOptions, socketProtocol] = splitClientOptions(clientOptions ?? {});
        return makeClient(RpcClient.layerProtocolSocket(socketProtocol).pipe(Layer.provide(serialization)), makeOptions);
    };

    const clientSubprocess = <E, R>(spawn: Parameters<typeof Subprocess.layerProtocol<E, R>>[0], clientOptions?: ClientMakeOptions & NonNullable<Parameters<typeof Subprocess.layerProtocol>[1]>) => {
        const [makeOptions, subprocessProtocol] = splitClientOptions(clientOptions ?? {});
        return makeClient(Subprocess.layerProtocol(spawn, subprocessProtocol).pipe(Layer.provide(serialization)), makeOptions);
    };

    const testClient = (clientOptions?: Omit<NonNullable<Parameters<typeof RpcTest.makeClient>[1]>, 'flatten'>) => {
        if (telemetryOnRequest === undefined) {
            return RpcTest.makeClient(group, clientOptions);
        }
        return Effect.gen(function* () {
            let clientWrite: (response: Parameters<Parameters<typeof RpcServer.makeNoSerialization<Rpcs>>[1]['onFromServer']>[0]) => Effect.Effect<void> = Function.constant(Effect.void);
            const server = yield* RpcServer.makeNoSerialization(group, {
                disableFatalDefects: clientOptions?.disableFatalDefects,
                spanPrefix: clientOptions?.spanPrefix,
                spanAttributes: clientOptions?.spanAttributes,
                onFromServer: (response) => clientWrite(response),
            });
            const created = yield* RpcClient.makeNoSerialization(group, {
                supportsAck: true,
                spanPrefix: clientOptions?.spanPrefix,
                spanAttributes: clientOptions?.spanAttributes,
                onFromClient: ({ message }) => server.write(0, message, { onRequest: telemetryOnRequest }),
            });
            clientWrite = created.write;
            return Middleware.Telemetry.wrapClient(created.client);
        });
    };

    return {
        group,
        openRpc,
        serveHttp,
        serveSocket,
        serveStdio,
        clientHttp,
        clientWebSocket,
        clientSocket,
        clientSubprocess,
        testClient,
    };
};

const Endpoint = {
    make,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Endpoint };
