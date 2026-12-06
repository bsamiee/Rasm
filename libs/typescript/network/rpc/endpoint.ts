import { Cause, Context, Effect, Function, Layer, Logger, Predicate, Schema, type SchemaAST, Struct } from 'effect';
import { HttpRouter, HttpServerResponse } from 'effect/http';
import { OpenRpc, Rpc, RpcClient, RpcGroup, type RpcMessage, RpcSerialization, RpcServer, RpcTest } from 'effect/rpc';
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

const hasRpcError = (node: SchemaAST.AST, seen = new Set<SchemaAST.AST>()): boolean => {
    if (node === RpcError.ast || (node._tag === 'Declaration' && node.run === RpcError.ast.run)) {
        return true;
    }
    if (seen.has(node)) {
        return false;
    }
    seen.add(node);
    if (node._tag === 'Union') {
        return node.types.some((member) => hasRpcError(member, seen));
    }
    return node._tag === 'Suspend' && hasRpcError(node.thunk(), seen);
};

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
    readonly #onRequest: (<X, E, R>(effect: Effect.Effect<X, E, R>, request: { readonly tag: string }) => Effect.Effect<X, E, R>) | undefined;
    #openRpc: OpenRpc.OpenRPCSpec | undefined;

    private constructor(group: RpcGroup.RpcGroup<Rpcs>, options?: EndpointOptions) {
        this.group = group;
        this.#info = options?.info ?? { title: 'RPC Endpoint', version: '0.0.0' };
        this.#servers = options?.servers;
        this.#serialization = options?.serialization ?? RpcSerialization.layerNdjson;
        this.#onInvalidRequest = options?.onInvalidRequest;
        if (options?.telemetry === true) {
            const preInstrumented = new Set(
                group.requests
                    .values()
                    .filter((rpc) => Predicate.hasProperty(rpc, 'middlewares') && rpc.middlewares instanceof Set && rpc.middlewares.has(Telemetry))
                    .map((rpc) => rpc._tag),
            );
            this.#onRequest = preInstrumented.size === 0 ? Telemetry.onRequest : (effect, request) => (preInstrumented.has(request.tag) ? effect : Telemetry.onRequest(effect, request));
        }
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
            if (!Rpc.isRpc(rpc) || Context.getOrUndefined(rpc.annotations, OpenRpc.Errors) !== undefined || !hasRpcError(Rpc.exitSchema(rpc).error.ast)) {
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

    #serveWithProtocol<Transport>(transportLayer: Layer.Layer<RpcServer.Protocol, never, Transport | RpcSerialization.RpcSerialization>, serverOptions?: BaseServerOptions): Layer.Layer<never, never, Transport | Rpc.ToHandler<Rpcs> | Rpc.Middleware<Rpcs> | Rpc.ServicesServer<Rpcs>> {
        const { discoverMethod = false, onInvalidRequest = this.#onInvalidRequest, ...rest } = serverOptions ?? {};
        if (discoverMethod && this.group.requests.has(DISCOVER_RPC._tag)) {
            throw new Cause.IllegalArgumentError(`RpcGroup already defines ${DISCOVER_RPC._tag}`);
        }
        const protocolLayer = transportLayer.pipe(Layer.provide(this.#serialization));
        const runOptions = { ...rest, onInvalidRequest, onRequest: this.#onRequest };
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

    #makeClient<E, R>(protocol: Layer.Layer<RpcClient.Protocol, E, R | RpcSerialization.RpcSerialization>, makeOptions: ClientMakeOptions) {
        return Effect.gen({ self: this }, function* () {
            const context = yield* protocol.pipe(Layer.provide(this.#serialization), Layer.build);
            const client = yield* RpcClient.make(this.group, makeOptions).pipe(Effect.provide(context));
            return this.#onRequest === undefined ? client : Telemetry.wrapClient(client);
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

    testClient(clientOptions?: Omit<NonNullable<Parameters<typeof RpcTest.makeClient>[1]>, 'flatten'>) {
        const onRequest = this.#onRequest;
        if (onRequest === undefined) {
            return RpcTest.makeClient(this.group, clientOptions);
        }
        return Effect.gen({ self: this }, function* () {
            let clientWrite: (response: RpcMessage.FromServer<Rpcs>) => Effect.Effect<void> = Function.constant(Effect.void);
            const server = yield* RpcServer.makeNoSerialization(this.group, {
                disableFatalDefects: clientOptions?.disableFatalDefects,
                spanPrefix: clientOptions?.spanPrefix,
                spanAttributes: clientOptions?.spanAttributes,
                onFromServer: (response) => clientWrite(response),
            });
            const created = yield* RpcClient.makeNoSerialization(this.group, {
                supportsAck: true,
                spanPrefix: clientOptions?.spanPrefix,
                spanAttributes: clientOptions?.spanAttributes,
                onFromClient: ({ message }) => server.write(0, message, { onRequest }),
            });
            clientWrite = created.write;
            return Telemetry.wrapClient(created.client);
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Endpoint };
