import { Array, Cause, Context, Effect, Function, Layer, Logger, Option, Predicate, Schema, type SchemaAST, type Scope, type Stdio } from 'effect';
import { type HttpClient, HttpRouter, HttpServerResponse } from 'effect/http';
import { OpenRpc, Rpc, RpcClient, type RpcClientError, RpcGroup, RpcSerialization, RpcServer, RpcTest } from 'effect/rpc';
import { Socket, type SocketServer } from 'effect/socket';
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
type HttpServerOptions = Omit<Parameters<typeof RpcServer.layerHttp>[0], 'group'> & {
    readonly discoveryPath?: HttpRouter.PathInput | undefined;
    readonly discoverMethod?: boolean | undefined;
};
type StdioServerOptions = BaseServerOptions & NonNullable<Parameters<typeof RpcServer.layerProtocolStdio>[0]>;
type ClientMakeOptions = Omit<NonNullable<Parameters<typeof RpcClient.make>[1]>, 'flatten'>;
type HttpClientOptions = ClientMakeOptions & Omit<Parameters<typeof RpcClient.layerProtocolHttp>[0], 'url'>;
type SocketClientOptions = ClientMakeOptions & NonNullable<Parameters<typeof RpcClient.layerProtocolSocket>[0]>;
type WebSocketClientOptions = SocketClientOptions & NonNullable<Parameters<typeof Socket.layerWebSocket>[1]>;
type SubprocessClientOptions = ClientMakeOptions & NonNullable<Parameters<typeof Subprocess.layerProtocol>[1]>;
type TestClientOptions = Omit<NonNullable<Parameters<typeof RpcTest.makeClient>[1]>, 'flatten'>;
type SubprocessSpawn<E, R> = Parameters<typeof Subprocess.layerProtocol<E, R>>[0];
type WebSocketUrl = Parameters<typeof Socket.layerWebSocket>[0];

interface EndpointInstance<Rpcs extends Rpc.Any> {
    readonly group: RpcGroup.RpcGroup<Rpcs>;
    readonly openRpc: () => OpenRpc.OpenRPCSpec;
    readonly serveHttp: (options: HttpServerOptions) => Layer.Layer<never, never, HttpRouter.HttpRouter | ServerRequirements<Rpcs>>;
    readonly serveSocket: (options?: BaseServerOptions) => Layer.Layer<never, never, SocketServer.SocketServer | ServerRequirements<Rpcs>>;
    readonly serveStdio: (options?: StdioServerOptions) => Layer.Layer<never, never, Stdio.Stdio | ServerRequirements<Rpcs>>;
    readonly clientHttp: (url: string, options?: HttpClientOptions) => Effect.Effect<RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError>, never, HttpClient.HttpClient | Rpc.MiddlewareClient<Rpcs> | Scope.Scope>;
    readonly clientWebSocket: (url: WebSocketUrl, options?: WebSocketClientOptions) => Effect.Effect<RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError>, never, Socket.WebSocketConstructor | Rpc.MiddlewareClient<Rpcs> | Scope.Scope>;
    readonly clientSocket: (options?: SocketClientOptions) => Effect.Effect<RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError>, never, Socket.Socket | Rpc.MiddlewareClient<Rpcs> | Scope.Scope>;
    readonly clientSubprocess: <E, R>(spawn: SubprocessSpawn<E, R>, options?: SubprocessClientOptions) => Effect.Effect<RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError>, never, Exclude<R, Scope.Scope> | Rpc.MiddlewareClient<Rpcs> | Scope.Scope>;
    readonly testClient: (options?: TestClientOptions) => Effect.Effect<RpcClient.RpcClient<Rpcs>, never, Scope.Scope | Rpc.ToHandler<Rpcs> | Rpc.Middleware<Rpcs> | Rpc.MiddlewareClient<Rpcs>>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_INFO: OpenRpc.OpenRPCInfo = { title: 'RPC Endpoint', version: '0.0.0' };
const DISCOVER_RPC = Rpc.make('rpc.discover', {
    payload: Schema.Union([Schema.Tuple([]), Schema.Record(Schema.String, Schema.Never), Schema.Void]),
    success: Schema.Json,
});
const DISCOVER_GROUP = RpcGroup.make(DISCOVER_RPC);
const NOOP_WRITE = Function.constant(Effect.void);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isRpcWithProps = (value: unknown): value is Rpc.AnyWithProps => Rpc.isRpc(value) && Schema.isSchema(value.payloadSchema) && Schema.isSchema(value.successSchema) && Schema.isSchema(value.errorSchema);

const childAsts = (ast: SchemaAST.AST): readonly SchemaAST.AST[] => {
    if (ast._tag === 'Union') {
        return ast.types;
    }
    return ast._tag === 'Suspend' ? [ast.thunk()] : [];
};

const containsAst = (root: SchemaAST.AST, target: SchemaAST.AST): boolean => {
    const stack: SchemaAST.AST[] = [root];
    const seen = new Set<SchemaAST.AST>();
    while (stack.length > 0) {
        const current = stack.pop();
        if (current !== undefined && !seen.has(current)) {
            if (current === target) {
                return true;
            }
            seen.add(current);
            stack.push(...childAsts(current));
        }
    }
    return false;
};

const toJsonValue = (value: unknown): Schema.Json => {
    if (value === null || Predicate.isString(value) || Predicate.isBoolean(value)) {
        return value;
    }
    if (Predicate.isNumber(value)) {
        return Number.isFinite(value) ? value : null;
    }
    if (Array.isArray(value)) {
        return value.map(toJsonValue);
    }
    if (!Predicate.isObject(value)) {
        return null;
    }
    const clean: Record<string, Schema.Json> = {};
    for (const [key, entry] of Object.entries(value)) {
        if (entry !== undefined) {
            clean[key] = toJsonValue(entry);
        }
    }
    return clean;
};

const enrichSpec = <Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>, spec: OpenRpc.OpenRPCSpec): OpenRpc.OpenRPCSpec => {
    if (Option.isSome(Context.getOption(group.annotations, OpenRpc.Errors))) {
        return spec;
    }
    const methods = spec.methods.map((method) => {
        const rpc = group.requests.get(method.name);
        if (!isRpcWithProps(rpc) || Option.isSome(Context.getOption(rpc.annotations, OpenRpc.Errors)) || !containsAst(Rpc.exitSchema(rpc).error.ast, RpcError.ast)) {
            return method;
        }
        const existing = method.errors ?? [];
        const existingCodes = new Set(existing.map((error) => error.code));
        const extra = RpcError.openRpcErrors.filter((error) => !existingCodes.has(error.code));
        return { ...method, errors: [...existing, ...extra] };
    });
    return { ...spec, methods };
};

const makeTelemetryOnRequest = <Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>) => {
    const preInstrumented = new Set<string>();
    for (const [tag, rpc] of group.requests) {
        if (isRpcWithProps(rpc) && [...rpc.middlewares].some((middleware) => middleware.key === Middleware.Telemetry.key)) {
            preInstrumented.add(tag);
        }
    }
    return <X, E, R>(effect: Effect.Effect<X, E, R>, request: { readonly tag: string }): Effect.Effect<X, E, R> => (preInstrumented.has(request.tag) ? effect : Middleware.Telemetry.onRequest(effect, request));
};

const discoverLayer = (openRpc: () => OpenRpc.OpenRPCSpec) => DISCOVER_GROUP.toLayer({ 'rpc.discover': () => Effect.sync(() => toJsonValue(openRpc())) });

const withTelemetry = <Rpcs extends Rpc.Any, E>(enabled: boolean, client: RpcClient.RpcClient<Rpcs, E>): RpcClient.RpcClient<Rpcs, E> => (enabled ? Middleware.Telemetry.wrapClient(client) : client);

// --- [COMPOSITION] ---------------------------------------------------------------------

const make = <Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>, options?: EndpointOptions): EndpointInstance<Rpcs> => {
    const info = options?.info ?? DEFAULT_INFO;
    const servers = options?.servers;
    const serialization = options?.serialization ?? RpcSerialization.layerNdjson;
    const telemetry = options?.telemetry ?? false;
    const defaultOnInvalidRequest = options?.onInvalidRequest;
    const telemetryOnRequest = telemetry ? makeTelemetryOnRequest(group) : undefined;
    let cachedDoc: Option.Option<OpenRpc.OpenRPCSpec> = Option.none();

    const openRpc = (): OpenRpc.OpenRPCSpec => {
        if (Option.isSome(cachedDoc)) {
            return cachedDoc.value;
        }
        const built = enrichSpec(group, OpenRpc.fromRpcGroup(group, { info, servers }));
        cachedDoc = Option.some(built);
        return built;
    };

    const serveWithProtocol = <Transport>(transportLayer: Layer.Layer<RpcServer.Protocol, never, Transport | RpcSerialization.RpcSerialization>, serverOptions?: BaseServerOptions): Layer.Layer<never, never, Transport | ServerRequirements<Rpcs>> => {
        const { discoverMethod = false, onInvalidRequest = defaultOnInvalidRequest, ...rest } = serverOptions ?? {};
        if (discoverMethod && group.requests.has(DISCOVER_RPC._tag)) {
            throw new Cause.IllegalArgumentError(`RpcGroup already defines ${DISCOVER_RPC._tag}`);
        }
        const protocolLayer = transportLayer.pipe(Layer.provide(serialization));
        const runOptions = { ...rest, onInvalidRequest, onRequest: telemetryOnRequest };
        if (discoverMethod) {
            return RpcServer.make(group.merge(DISCOVER_GROUP), runOptions).pipe(Effect.forkScoped, Layer.effectDiscard, Layer.provide(discoverLayer(openRpc)), Layer.provide(protocolLayer));
        }
        return RpcServer.make(group, runOptions).pipe(Effect.forkScoped, Layer.effectDiscard, Layer.provide(protocolLayer));
    };

    const makeClient = <E, R>(protocol: Layer.Layer<RpcClient.Protocol, E, R>, makeOptions: ClientMakeOptions) =>
        Effect.flatMap(Layer.build(protocol), (context) =>
            RpcClient.make(group, makeOptions).pipe(
                Effect.map((client) => withTelemetry(telemetry, client)),
                Effect.provide(context),
            ),
        );

    const serveHttp = (serverOptions: HttpServerOptions): Layer.Layer<never, never, HttpRouter.HttpRouter | ServerRequirements<Rpcs>> => {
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

    const serveSocket = (serverOptions?: BaseServerOptions): Layer.Layer<never, never, SocketServer.SocketServer | ServerRequirements<Rpcs>> => serveWithProtocol(RpcServer.layerProtocolSocketServer, serverOptions);

    const serveStdio = (serverOptions?: StdioServerOptions): Layer.Layer<never, never, Stdio.Stdio | ServerRequirements<Rpcs>> => {
        const { onStdinEnd, ...rest } = serverOptions ?? {};
        return serveWithProtocol(RpcServer.layerProtocolStdio({ onStdinEnd }), rest).pipe(Layer.provideMerge(Layer.succeed(Logger.LogToStderr)(true)));
    };

    const clientHttp = (url: string, clientOptions?: HttpClientOptions) => {
        const { spanPrefix, spanAttributes, generateRequestId, disableTracing, transformClient, batch } = clientOptions ?? {};
        const protocol = RpcClient.layerProtocolHttp({ url, ...(transformClient === undefined ? {} : { transformClient }), batch }).pipe(Layer.provide(serialization));
        return makeClient(protocol, { spanPrefix, spanAttributes, generateRequestId, disableTracing });
    };

    const clientWebSocket = (url: WebSocketUrl, clientOptions?: WebSocketClientOptions) => {
        const { spanPrefix, spanAttributes, generateRequestId, disableTracing, openTimeout, protocols, headers, highWaterMark, ...socketProtocol } = clientOptions ?? {};
        const protocol = RpcClient.layerProtocolSocket(socketProtocol).pipe(Layer.provide(Socket.layerWebSocket(url, { openTimeout, protocols, headers, highWaterMark })), Layer.provide(serialization));
        return makeClient(protocol, { spanPrefix, spanAttributes, generateRequestId, disableTracing });
    };

    const clientSocket = (clientOptions?: SocketClientOptions) => {
        const { spanPrefix, spanAttributes, generateRequestId, disableTracing, ...socketProtocol } = clientOptions ?? {};
        const protocol = RpcClient.layerProtocolSocket(socketProtocol).pipe(Layer.provide(serialization));
        return makeClient(protocol, { spanPrefix, spanAttributes, generateRequestId, disableTracing });
    };

    const clientSubprocess = <E, R>(spawn: SubprocessSpawn<E, R>, clientOptions?: SubprocessClientOptions) => {
        const { spanPrefix, spanAttributes, generateRequestId, disableTracing, ...subprocessProtocol } = clientOptions ?? {};
        const protocol = Subprocess.layerProtocol(spawn, subprocessProtocol).pipe(Layer.provide(serialization));
        return makeClient(protocol, { spanPrefix, spanAttributes, generateRequestId, disableTracing });
    };

    const testClient = (clientOptions?: TestClientOptions) => {
        if (telemetryOnRequest === undefined) {
            return RpcTest.makeClient(group, clientOptions);
        }
        return Effect.gen(function* () {
            let clientWrite: (response: Parameters<Parameters<typeof RpcServer.makeNoSerialization<Rpcs>>[1]['onFromServer']>[0]) => Effect.Effect<void> = NOOP_WRITE;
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
