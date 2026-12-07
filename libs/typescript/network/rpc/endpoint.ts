import { Cause, Context, Effect, Function, Layer, Logger, Match, Option, Predicate, Result, Schema, type SchemaAST, Struct } from 'effect';
import { HttpRouter, HttpServerResponse } from 'effect/http';
import { OpenRpc, Rpc, RpcClient, RpcGroup, type RpcMessage, RpcSerialization, RpcServer, RpcTest } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { RpcError } from '#/errors';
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
type OnRequest = <X, E, R>(effect: Effect.Effect<X, E, R>, request: { readonly tag: string }) => Effect.Effect<X, E, R>;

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

const hasRpcError = (node: SchemaAST.AST, seen = new Set<SchemaAST.AST>()): boolean => {
    const visit = (): boolean => {
        seen.add(node);
        return Match.value(node).pipe(
            Match.when({ _tag: 'Union' }, ({ types }) => types.some((member) => hasRpcError(member, seen))),
            Match.when({ _tag: 'Suspend' }, ({ thunk }) => hasRpcError(thunk(), seen)),
            Match.orElse(Function.constFalse),
        );
    };
    return node === RpcError.ast || (node._tag === 'Declaration' && node.run === RpcError.ast.run) || (!seen.has(node) && visit());
};

const splitClientOptions = <O extends ClientMakeOptions>({ spanPrefix, spanAttributes, generateRequestId, disableTracing, ...rest }: O) => [{ spanPrefix, spanAttributes, generateRequestId, disableTracing }, rest] as const;

const buildOnRequest = <Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>, enabled: boolean | undefined): OnRequest | undefined => {
    const preInstrumented =
        enabled === true
            ? new Set(
                  group.requests
                      .values()
                      .filter((rpc) => Predicate.hasProperty(rpc, 'middlewares') && rpc.middlewares instanceof Set && rpc.middlewares.has(Telemetry))
                      .map((rpc) => rpc._tag),
              )
            : undefined;
    const filterInstrumented: OnRequest | undefined = preInstrumented === undefined ? undefined : (effect, request) => (preInstrumented.has(request.tag) ? effect : Telemetry.onRequest(effect, request));
    return preInstrumented?.size === 0 ? Telemetry.onRequest : filterInstrumented;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

class Endpoint<Rpcs extends Rpc.Any> {
    // --- [CONSTRUCTORS]

    static readonly make = <GroupRpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<GroupRpcs>, options?: EndpointOptions) => new Endpoint(group, options);

    readonly group: RpcGroup.RpcGroup<Rpcs>;
    readonly #info: OpenRpc.OpenRPCInfo;
    readonly #servers: readonly OpenRpc.OpenRPCServer[] | undefined;
    readonly #serialization: Layer.Layer<RpcSerialization.RpcSerialization>;
    readonly #onInvalidRequest: ((invalid: RpcServer.InvalidRequest) => Effect.Effect<void>) | undefined;
    readonly #onRequest: OnRequest | undefined;
    #openRpc: OpenRpc.OpenRPCSpec | undefined;

    private constructor(group: RpcGroup.RpcGroup<Rpcs>, options?: EndpointOptions) {
        this.group = group;
        this.#info = options?.info ?? { title: 'RPC Endpoint', version: '0.0.0' };
        this.#servers = options?.servers;
        this.#serialization = options?.serialization ?? RpcSerialization.layerNdjson;
        this.#onInvalidRequest = options?.onInvalidRequest;
        this.#onRequest = buildOnRequest(group, options?.telemetry);
    }

    // --- [SPEC]

    openRpc(): OpenRpc.OpenRPCSpec {
        return Option.fromUndefinedOr(this.#openRpc).pipe(
            Option.getOrElse(() => {
                const spec = OpenRpc.fromRpcGroup(this.group, { info: this.#info, servers: this.#servers });
                const enrichMethod = (method: OpenRpc.OpenRPCMethod): OpenRpc.OpenRPCMethod => {
                    const rpc = this.group.requests.get(method.name);
                    const skip = !Rpc.isRpc(rpc) || Context.getOrUndefined(rpc.annotations, OpenRpc.Errors) !== undefined || !hasRpcError(Rpc.exitSchema(rpc).error.ast);
                    const appendErrors = (): OpenRpc.OpenRPCMethod => {
                        const existing = method.errors ?? [];
                        const existingCodes = new Set(existing.values().map(Struct.get('code')));
                        return { ...method, errors: [...existing, ...RpcError.openRpcErrors.filter((error) => !existingCodes.has(error.code))] };
                    };
                    return skip ? method : appendErrors();
                };
                const resolved = Context.getOrUndefined(this.group.annotations, OpenRpc.Errors) === undefined ? { ...spec, methods: spec.methods.map(enrichMethod) } : spec;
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
        return onRequest === undefined
            ? RpcTest.makeClient(this.group, clientOptions)
            : Effect.gen({ self: this }, function* () {
                  let clientWrite: (response: RpcMessage.FromServer<Rpcs>) => Effect.Effect<void> = Function.constant(Effect.void);
                  const shared = { spanPrefix: clientOptions?.spanPrefix, spanAttributes: clientOptions?.spanAttributes };
                  const server = yield* RpcServer.makeNoSerialization(this.group, { ...shared, disableFatalDefects: clientOptions?.disableFatalDefects, onFromServer: (response) => clientWrite(response) });
                  const created = yield* RpcClient.makeNoSerialization(this.group, { ...shared, supportsAck: true, onFromClient: ({ message }) => server.write(0, message, { onRequest }) });
                  clientWrite = created.write;
                  return Telemetry.wrapClient(created.client);
              });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Endpoint };
