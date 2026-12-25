import { OriginPolicy } from '@rasm/http/policy/origin';
import { Array, Cause, Context, Duration, Effect, Layer, Option, Order, Record, Result, Schema, Stream, Struct } from 'effect';
import { McpProtocol, McpSchema, McpServer, type Toolkit } from 'effect/ai';
import { HttpBody, HttpRouter, HttpServer, HttpServerRequest, HttpServerRespondable, HttpServerResponse, HttpStatus, Url } from 'effect/http';
import { Host, NetAddress } from 'effect/net';
import { KeyValueStore } from 'effect/persistence';
import { type RpcMessage, RpcSerialization } from 'effect/rpc';
import { Handle } from '#/handle';
import { openRegistry } from '#/registry';
import { makeResource } from '#/resource';
import { registerToolkit } from '#/toolkit';

// --- [TYPES] ---------------------------------------------------------------------------

type Transport = Pick<Parameters<typeof McpServer.layerStdio>[0], 'extensions' | 'cacheHints'> & { readonly protocols?: Array.NonEmptyReadonlyArray<McpProtocol.ProtocolAdapter> | undefined };
type Settings = Parameters<typeof openRegistry>[0];
type Options<A, E, R, ES, RS> = Omit<Settings, 'title' | 'retention' | 'notices' | 'answerWithin' | 'reportWithin'> & { readonly [Limit in 'retention' | 'notices' | 'answerWithin' | 'reportWithin']?: Settings[Limit] | undefined } & {
    readonly registrations: Layer.Layer<A, E, R>;
    readonly store?: Layer.Layer<KeyValueStore.KeyValueStore, ES, RS> | undefined;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const isListen = Schema.is(Schema.Struct({ 'mcp-method': Schema.Literal('subscriptions/listen') }));
const isCalled = Schema.is(Schema.Struct({ _tag: Schema.tag('Request'), id: Schema.Union([Schema.String, Schema.Finite]), isNotification: Schema.optionalKey(Schema.Never) }));

const outsideCall = Effect.die(new Cause.IllegalArgumentError('a handle belongs to a tool call, and none runs here'));
const handles = McpServer.middleware<{ provides: Handle }>()((effect) => Effect.provideService(effect, Handle, { id: '', get: () => outsideCall, set: () => outsideCall, update: () => outsideCall, modify: () => outsideCall }));

// --- [COMPOSITION] ---------------------------------------------------------------------

class Server extends Context.Service<Server, Effect.Success<ReturnType<typeof openRegistry>>['service']>()('@rasm/mcp/server') {
    static readonly protocols: Array.NonEmptyReadonlyArray<McpProtocol.ProtocolAdapter> = Option.getOrThrow(
        Option.liftPredicate(
            Array.sortWith(Record.values(McpProtocol), (adapter: McpProtocol.ProtocolAdapter) => adapter.protocolVersion, Order.flip(Order.String)),
            Array.isArrayNonEmpty,
        ),
    );

    static readonly defaults = { retention: Duration.hours(1), notices: 256, ...Struct.Record(['answerWithin', 'reportWithin'], Duration.seconds(50)) } as const;

    // --- [TRANSPORTS]

    static readonly layer = <A, E, R, ES = never, RS = never>({ registrations, store = KeyValueStore.layerMemory, retention = Server.defaults.retention, notices = Server.defaults.notices, answerWithin = Server.defaults.answerWithin, reportWithin = Server.defaults.reportWithin, ...options }: Options<A, E, R, ES, RS>) =>
        Effect.gen(function* () {
            const { service, server, drain } = yield* openRegistry({ ...options, retention, notices, answerWithin, reportWithin });
            const built = yield* registrations.pipe(Layer.provide([handles.layer, Layer.succeedContext(Context.make(McpServer.McpServer, server).pipe(Context.add(Server, service)))]), Layer.build);
            yield* Effect.addFinalizer(() => drain);
            return Context.add(built, Server, service);
        }).pipe(Layer.effectContext, Layer.provide(store));

    static readonly layerStdio = <A, E, R, ES = never, RS = never>({ protocols = Server.protocols, extensions, cacheHints, onStdinEnd, maxBufferSize, ...options }: Options<A, E, R, ES, RS> & Transport & Pick<Parameters<typeof McpServer.layerStdio>[0], 'onStdinEnd' | 'maxBufferSize'>) =>
        Effect.flatMap(Server, (server) => Effect.map(server.instructions, (instructions) => McpServer.layerStdio({ ...server.implementation, protocols, instructions, extensions, cacheHints, onStdinEnd, maxBufferSize }))).pipe(
            Layer.unwrap,
            Layer.provideMerge(Server.layer(options)),
            Layer.provide(McpServer.McpServer.layer),
        );

    static readonly layerHttp = <A, E, R, ES = never, RS = never>({
        path = '/mcp',
        address,
        hosts = [],
        protocols = Server.protocols,
        extensions,
        cacheHints,
        maxSessions,
        allowSubscriptions,
        allowSessionTermination = true,
        ...options
    }: Options<A, E, R, ES, RS> & Transport & Pick<Parameters<typeof McpServer.layerHttp>[0], 'maxSessions' | 'allowSubscriptions' | 'allowSessionTermination'> & { readonly path?: HttpRouter.PathInput | undefined; readonly address?: Host.HostPort | undefined; readonly hosts?: readonly string[] | undefined }) =>
        Effect.gen(function* () {
            const [server, listening] = yield* Effect.all([Server, Effect.serviceOption(HttpServer.HttpServer)]);
            const bound = Option.fromUndefinedOr(address).pipe(
                Option.orElse(() =>
                    listening.pipe(
                        Option.map(Struct.get('address')),
                        Option.filter(NetAddress.isInetAddress),
                        Option.map(({ address: host, port }) => Host.hostPortUnsafe(host, port)),
                    ),
                ),
            );
            const names = [...hosts, 'localhost', ...NetAddress.loopbackAddresses.map(NetAddress.formatUrlHost)];
            const stated = yield* Effect.fromResult(Result.all(Array.cartesianWith(['http', 'https'], [...names, ...Option.toArray(Option.map(bound, Host.formatHostPort))], (scheme, host) => Url.fromString(`${scheme}://${host}`))));
            const urls = Option.match(bound, { onNone: () => stated, onSome: ({ port }) => stated.flatMap((url) => [url, Url.setPort(url, port)]) });
            const policy = OriginPolicy.make({ hosts: urls.map(Struct.get('host')) });
            const guard = HttpRouter.middleware((respond) =>
                Effect.matchEffect(policy.checkAuthority(), {
                    onFailure: HttpServerRespondable.toResponse,
                    onSuccess: () =>
                        Effect.zipWith(respond, HttpServerRequest.HttpServerRequest, (response, { headers }) =>
                            response.body._tag === 'Stream' && isListen(headers) ? HttpServerResponse.setBody(response, HttpBody.stream(Stream.interruptWhen(response.body.stream, server.draining), response.body.contentType, response.body.contentLength)) : response,
                        ),
                }),
            );
            return McpServer.layerHttp({ ...server.implementation, path, protocols, instructions: yield* server.instructions, extensions, cacheHints, maxSessions, allowSubscriptions, allowSessionTermination, allowedOrigins: urls.map(Struct.get('origin')) }).pipe(Layer.provide(guard.layer));
        }).pipe(Layer.unwrap, Layer.provideMerge(Server.layer(options)), Layer.provide(McpServer.McpServer.layer));

    static readonly layerUnavailable = (cause: Cause.Cause<unknown>, { path = '/mcp' }: { readonly path?: HttpRouter.PathInput | undefined } = {}) => {
        const message = Cause.pretty(cause);
        const serialization = RpcSerialization.jsonRpc({ strict: true });
        const refusal = HttpServerResponse.text(message, { status: HttpStatus.fromLiteral('ServiceUnavailable') });
        const exit: RpcMessage.ResponseExitEncoded['exit'] = { _tag: 'Failure', cause: [{ _tag: 'Fail', error: McpSchema.InternalError.make({ message }) }] };
        const answerUnavailable = Effect.gen(function* () {
            const request = yield* HttpServerRequest.HttpServerRequest;
            const parser = serialization.makeUnsafe();
            const body = yield* request.text;
            return Result.match(
                Result.try(() => parser.decode(body)),
                {
                    onFailure: () => HttpServerResponse.jsonUnsafe({ jsonrpc: '2.0', id: null, error: { code: McpSchema.PARSE_ERROR_CODE, message: `${request.method} ${request.url} holds no JSON-RPC message` } }),
                    onSuccess: (messages) => {
                        const encoded = parser.encode(messages.filter(isCalled).map(({ id }): RpcMessage.ResponseExitEncoded => ({ _tag: 'Exit', requestId: id, exit })));
                        return encoded === undefined ? HttpServerResponse.empty({ status: HttpStatus.fromLiteral('Accepted') }) : HttpServerResponse.raw(encoded, { contentType: serialization.contentType });
                    },
                },
            );
        });
        return Layer.mergeAll(Layer.effectDiscard(Effect.logError('application failed to start', cause)), HttpRouter.add('POST', path, answerUnavailable), HttpRouter.add('GET', path, refusal), HttpRouter.add('DELETE', path, refusal));
    };

    // --- [REGISTRATIONS]

    static readonly toolkit = <Tools extends Parameters<typeof registerToolkit>[0]['tools']>(toolkit: Toolkit.Toolkit<Tools>, options?: Parameters<typeof registerToolkit<Tools>>[1]) => Layer.effectDiscard(registerToolkit(toolkit, options));

    static readonly resource = makeResource(Server.useSync(Struct.get('uri')));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Server };
