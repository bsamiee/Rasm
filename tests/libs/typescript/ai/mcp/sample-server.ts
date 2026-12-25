import { createServer } from 'node:http';
import { MIMEType } from 'node:util';
import { layerAead, layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { layerServer } from '@effect/platform-node/NodeHttpServer';
import { assert } from '@effect/vitest';
import { Annotations } from '@rasm/mcp/annotations';
import { Server } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Array, Cause, Context, Deferred, Duration, Effect, FiberDiagnostics, Layer, Option, Predicate, Record, Ref, Schema, Stream, String, Struct, SubscriptionRef, UndefinedOr } from 'effect';
import { McpProtocol, McpSchema, McpTest, Tool, Toolkit } from 'effect/ai';
import { Sse } from 'effect/encoding';
import { HttpRouter, HttpServer } from 'effect/http';
import { HttpApiSchema } from 'effect/http-api';
import { Host } from 'effect/net';
import type { KeyValueStore } from 'effect/persistence';

// --- [VALUES] --------------------------------------------------------------------------

const PNG = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==';
const TEXT = 'This is a simple text response for testing.';
const MIXED = { text: 'Multiple content types test:', uri: 'test://mixed-content-resource', json: '{"test":"data","value":123}' } as const;
const STEPS = [0, 50, 100] as const;
const IDS = ['beta', 'opal', 'alpha'] as const;
const STATE = 'asked once';
const MANIFEST = { name: 'test', version: '1.2.3', description: 'Sample MCP server' } as const;
const INSTRUCTIONS = { stated: 'Specifiers come from results', shown: 'Simple text answers at once', hidden: 'Hidden tools stay unmentioned' } as const;
const CLIENT = { name: 'sample-client', version: '1.0.0' } as const;
const SETTLED = Duration.seconds(20);
const SETTINGS = { retention: Duration.minutes(1), notices: 64, answerWithin: Duration.minutes(1) } as const;
const NAMED_BY: Record.ReadonlyRecord<string, string> = { [McpSchema.ReadResource._tag]: 'uri', [McpSchema.CallTool._tag]: 'name', [McpSchema.GetPrompt._tag]: 'name' };

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);
const Events = HttpApiSchema.StreamSse({ data: Schema.Unknown });
const Meta = Schema.Struct({ _meta: Schema.Record(Schema.String, Schema.Unknown) });
const Weather = Schema.Struct({ temperature: Schema.Finite, conditions: Schema.String });
const Templated = Schema.Struct({ id: Schema.String, templateTest: Schema.Literal(true), data: Schema.String, version: Schema.Int });
const Valued = Schema.Struct({ value: Schema.String });
const { contentType } = HttpApiSchema.getResponseEncodingSchema(Json);
const Issued = Schema.fromJsonString(Schema.Struct({ handle: Schema.String.check(Schema.isUUID(7)) }));
const Call = Schema.Struct({ call: Schema.Int, tool: Schema.String });
const Early = Schema.fromJsonString(Schema.Struct({ early: Schema.Struct({ ...Call.fields, reason: Schema.Json }), running: Schema.Array(Call).pipe(Schema.optionalKey) }));
const Finished = Schema.fromJsonString(Schema.Struct({ notices: Schema.Array(Schema.Struct({ finished: Schema.Struct({ ...Call.fields, isError: Schema.optionalKey(Schema.Boolean), text: Schema.Array(Schema.String).pipe(Schema.optionalKey), interrupted: Schema.optionalKey(Schema.Boolean) }) })) }));
const SampleTools = Toolkit.make(
    Tool.make('test_simple_text', { description: 'Returns simple text', success: Schema.String }).annotate(Tool.Readonly, true).annotate(Annotations.Instructions, [INSTRUCTIONS.shown]),
    Tool.make('test_value', { description: 'Returns the value it is given', parameters: Valued, success: Schema.String }).annotate(Tool.Readonly, true).annotate(Annotations.Instructions, [INSTRUCTIONS.shown]),
    Tool.make('test_image_content', { description: 'Returns an image' }).annotate(Tool.Readonly, true),
    Tool.make('test_embedded_resource', { description: 'Returns an embedded resource' }).annotate(Tool.Readonly, true),
    Tool.make('test_multiple_content_types', { description: 'Returns text, an image, and an embedded resource' }).annotate(Tool.Readonly, true),
    Tool.make('test_structured', { description: 'Returns a structured result', success: Weather }).annotate(Tool.Readonly, true),
    Tool.make('test_error_handling', { description: 'Fails on every call', success: Schema.String, failure: Schema.ErrorInstance() }).annotate(Tool.Readonly, true),
    Tool.make('test_hidden', { description: 'Hidden from every caller', success: Schema.String }).annotate(Tool.Readonly, true).annotate(Annotations.Visibility, Effect.succeed(false)).annotate(Annotations.Instructions, [INSTRUCTIONS.hidden]),
    Tool.make('test_tool_with_progress', { description: 'Reports progress in three steps', success: Schema.String }).annotate(Tool.Readonly, true),
    Tool.make('test_input', { description: 'Asks for client input, then answers with the state it sealed', success: Schema.String, failure: McpSchema.InputRequired, dependencies: [McpSchema.McpRequestContext] }).annotate(Tool.Readonly, true),
);
class Probe extends Context.Service<Probe>()('@rasm/test-mcp/sample-server/Probe', {
    make: Effect.gen(function* () {
        const [calls, watched, versions] = yield* Effect.all([Ref.make<readonly string[]>([]), SubscriptionRef.make('open'), SubscriptionRef.make<Record.ReadonlyRecord<string, number>>({})]);
        return { calls, watched, versions };
    }),
}) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readLine = Schema.decodeUnknownOption(McpSchema.TextContent);
const decodeCall = Schema.decodeUnknownEffect(Schema.Struct({ result: McpSchema.CallToolResult }));
const decodeJson = Schema.decodeUnknownEffect(Json);
const encodeJson = Schema.encodeUnknownEffect(Json);
const decodeMeta = Schema.decodeUnknownOption(Meta);
const messages = (response: Response) =>
    Effect.promise(() => response.text()).pipe(
        Effect.filterOrFail(
            () => response.status === 200,
            () => new Cause.IllegalArgumentError(`Expected HTTP 200, received ${response.status}`),
        ),
        Effect.flatMap((text) =>
            new MIMEType(response.headers.get('content-type') ?? contentType).essence === Events.contentType
                ? Stream.succeed(text).pipe(
                      Stream.pipeThroughChannel(Sse.decodeSchema(Events.events)),
                      Stream.catchTag('Retry', () => Stream.empty),
                      Stream.map(Struct.get('data')),
                      Stream.runCollect,
                  )
                : Effect.forEach([text].filter(String.isNonEmpty), (record) => decodeJson(record)),
        ),
    );

const withDeadline = <A, E, R>(effect: Effect.Effect<A, E, R>, absent: string) => Effect.timeoutOrElse(effect, { duration: SETTLED, orElse: () => Effect.fail(new Cause.UnknownError(undefined, `${absent} after ${Duration.format(SETTLED)}`)) });

// --- [FIXTURES] ------------------------------------------------------------------------

const platform = Layer.merge(layerAead, layerSecureRandom);
const registrationsOf = ({ calls, watched, versions }: Probe['Service']) => {
    const called = <A, E, R>(name: string, answer: Effect.Effect<A, E, R>) => calls.pipe(Ref.update(Array.append(name)), Effect.andThen(answer));
    const image = McpSchema.ImageContent.make({ data: Uint8Array.fromBase64(PNG), mimeType: 'image/png' });
    const added = (name: string, blocks: readonly McpSchema.ContentBlock[]) =>
        called(
            name,
            ToolCall.use(({ addContent }) => Effect.forEach(blocks, addContent, { discard: true })),
        );
    const tools = Server.toolkit(SampleTools).pipe(
        Layer.provide(
            SampleTools.toLayer({
                test_simple_text: () => called('test_simple_text', Effect.succeed(TEXT)),
                test_value: ({ value }) => called('test_value', Effect.succeed(value)),
                test_image_content: () => added('test_image_content', [image]),
                test_embedded_resource: () => added('test_embedded_resource', [McpSchema.EmbeddedResource.make({ resource: McpSchema.TextResourceContents.make({ uri: 'test://embedded-resource', mimeType: 'text/plain', text: 'This is an embedded resource content.' }) })]),
                test_multiple_content_types: () => added('test_multiple_content_types', [McpSchema.TextContent.make({ text: MIXED.text }), image, McpSchema.EmbeddedResource.make({ resource: McpSchema.TextResourceContents.make({ uri: MIXED.uri, mimeType: 'application/json', text: MIXED.json }) })]),
                test_structured: () => called('test_structured', Effect.succeed({ temperature: 22.5, conditions: 'Partly cloudy' })),
                test_error_handling: () => called('test_error_handling', Effect.fail(new Cause.IllegalArgumentError('This tool intentionally returns an error for testing'))),
                test_hidden: () => called('test_hidden', Effect.succeed(TEXT)),
                test_tool_with_progress: () =>
                    called(
                        'test_tool_with_progress',
                        Stream.fromIterable(STEPS).pipe(
                            ToolCall.progress((progress) => ({ progress, total: 100 })),
                            Stream.runDrain,
                            Effect.as('done'),
                        ),
                    ),
                test_input: Effect.fnUntraced(function* () {
                    const { requestState } = yield* McpSchema.McpRequestContext;
                    return yield* called('test_input', UndefinedOr.match(requestState, { onUndefined: () => Effect.fail(McpSchema.InputRequired.make({ requestState: STATE })), onDefined: Effect.succeed }));
                }),
            }),
        ),
    );
    return Layer.mergeAll(
        tools,
        Server.resource({ name: 'static-text', description: 'Static text resource for suite', mimeType: 'text/plain', schema: Schema.String, content: Effect.succeed('This is the content of the static text resource.') }),
        Server.resource({ name: 'static-binary', description: 'Static binary resource for suite', mimeType: 'image/png', schema: Schema.Uint8Array, content: Effect.succeed(Uint8Array.fromBase64(PNG)) }),
        Server.resource({ name: 'watched-resource', description: 'Resource whose value changes', mimeType: 'text/plain', schema: Schema.String, changes: SubscriptionRef.changes(watched), content: SubscriptionRef.get(watched) }),
        Server.resource`template/${McpSchema.param('id', Schema.String)}/data`({
            name: 'template',
            description: 'Resource template with one variable',
            schema: Templated,
            changes: SubscriptionRef.changes(versions),
            completion: { id: () => Effect.succeed([...IDS]) },
            content: (_, id) => SubscriptionRef.get(versions).pipe(Effect.map((counts) => ({ id, templateTest: true as const, data: `Data for ID: ${id}`, version: counts[id] ?? 0 }))),
        }),
    );
};

const SampleServer = {
    PNG,
    INSTRUCTIONS,
    STATE,
    TEXT,
    Call,
    Early,
    Finished,
    withDeadline,
    listen: Effect.gen(function* () {
        const routes = HttpRouter.serve(Server.layerHttp({ ...MANIFEST, ...SETTINGS, path: '/', registrations: registrationsOf(yield* Probe.make) }), { disableListenLog: true, disableLogger: true });
        const listening = yield* routes.pipe(Layer.provideMerge(layerServer(createServer, { host: '127.0.0.1', port: 0 })), Layer.provide([HttpServer.layerServices, platform]), Layer.build);
        return new URL(HttpServer.formatAddress(Context.get(listening, HttpServer.HttpServer).address));
    }),
    withSupervisor: Effect.fnUntraced(function* <E, R>(run: (settle: Effect.Effect<void>) => Effect.Effect<void, E, R>) {
        const diagnostics = yield* FiberDiagnostics.make();
        yield* run(FiberDiagnostics.settle(diagnostics)).pipe(Effect.scoped, Effect.withSupervisor(diagnostics));
        assert.deepStrictEqual(yield* FiberDiagnostics.snapshot(diagnostics), []);
    }),
    readHandle: (line: string | undefined) => Schema.decodeUnknownOption(Issued)(line).pipe(Option.map(Struct.get('handle'))),
    lines: ({ content }: { readonly content: readonly unknown[] }) => Array.flatMap(content, (block) => Option.match(readLine(block), { onNone: Array.empty, onSome: ({ text }) => text.split('\n') })),
    names: (client: McpTest.Client) => Effect.map(client.listTools(), ({ tools }) => Array.map(tools, Struct.get('name'))),
    awaitListing: <A, E>(client: McpTest.Client, read: Effect.Effect<A, E>, done: Predicate.Predicate<A>) =>
        Stream.concat(Stream.succeed('initial'), Stream.fromQueue(client.notifications).pipe(Stream.map(Struct.get('method')), Stream.filter(String.endsWith('/list_changed')))).pipe(
            Stream.mapEffect(() => read),
            Stream.filter(done),
            Stream.runHead,
            Effect.flatMap(Effect.fromOption),
            (listing) => withDeadline(listing, 'no list change brings the awaited list'),
        ),
    connect: Effect.fnUntraced(function* <E = never, R = never>(
        extraRegistrations: Layer.Layer<never, E, R> = Layer.empty,
        { protocol = McpProtocol.v2025_11_25, ...settings }: Pick<Parameters<typeof Server.layer>[0], 'retention' | 'notices' | 'answerWithin' | 'endedBefore'> & { readonly store?: Layer.Layer<KeyValueStore.KeyValueStore>; readonly protocol?: McpProtocol.ProtocolAdapter } = {},
    ) {
        const [probe, serverReady] = yield* Effect.all([Probe.make, Deferred.make<Server['Service']>()]);
        const registrations = Layer.mergeAll(registrationsOf(probe), extraRegistrations, Layer.effectDiscard(Server.use((server) => Deferred.succeed(serverReady, server))));
        const client = yield* McpTest.makeClient(Server.layer({ ...MANIFEST, ...SETTINGS, ...settings, registrations }).pipe(Layer.provide(platform), Layer.orDie), { protocols: [protocol] });
        return { probe, client, server: yield* Deferred.await(serverReady) };
    }),
    open: Effect.fnUntraced(function* (protocol: McpProtocol.ProtocolAdapter, { handshake = true }: { readonly handshake?: boolean } = {}) {
        const [probe, address] = yield* Effect.all([Probe.make, Effect.fromResult(Host.hostPortFromString('192.0.2.10:7000'))]);
        const endpoint = Server.layerHttp({ ...MANIFEST, ...SETTINGS, address, hosts: ['mcp.example'], instructions: INSTRUCTIONS.stated, registrations: registrationsOf(probe) });
        const { handler, dispose } = HttpRouter.toWebHandler(endpoint.pipe(Layer.provide([HttpServer.layerServices, platform])), { disableLogger: true });
        yield* Effect.addFinalizer(() => Effect.promise(dispose));
        const stateless = Predicate.isTagged(protocol.runtime, 'Stateless');
        const post = (message: unknown, { headers = {} }: { readonly headers?: Record.ReadonlyRecord<string, string> } = {}) =>
            encodeJson(message).pipe(
                Effect.orDie,
                Effect.flatMap((body) => Effect.promise(() => handler(new Request('http://localhost/mcp', { method: 'POST', headers: { accept: `${contentType}, ${Events.contentType}`, 'content-type': contentType, ...headers }, body })))),
            );
        const initialize = post({ jsonrpc: McpSchema.JsonRpcRequest.fields.jsonrpc.literal, id: 1, method: McpSchema.Initialize._tag, params: { protocolVersion: protocol.protocolVersion, capabilities: {}, clientInfo: CLIENT } });
        const sessionHeaders = yield* stateless || !handshake
            ? Effect.succeed<Record.ReadonlyRecord<string, string>>({})
            : Effect.gen(function* () {
                  const answered = yield* initialize;
                  const headers = { 'mcp-session-id': yield* Effect.fromNullishOr(answered.headers.get('mcp-session-id')), 'Mcp-Protocol-Version': protocol.protocolVersion };
                  yield* post({ jsonrpc: McpSchema.JsonRpcNotification.fields.jsonrpc.literal, method: McpSchema.InitializedNotification._tag }, { headers });
                  return headers;
              });
        const call = (method: string, params: Record.ReadonlyRecord<string, unknown> = {}, id: string | number = 'request') => {
            const request = { jsonrpc: McpSchema.JsonRpcRequest.fields.jsonrpc.literal, id, method, params };
            return (
                stateless
                    ? post(
                          { ...request, params: { ...params, _meta: { ...Option.getOrUndefined(decodeMeta(params))?._meta, 'io.modelcontextprotocol/protocolVersion': protocol.protocolVersion, 'io.modelcontextprotocol/clientCapabilities': {}, 'io.modelcontextprotocol/clientInfo': CLIENT } } },
                          {
                              headers: {
                                  'MCP-Protocol-Version': protocol.protocolVersion,
                                  'Mcp-Method': method,
                                  ...Record.get(NAMED_BY, method).pipe(
                                      Option.flatMap((key) => Record.get(params, key)),
                                      Option.filter(Predicate.isString),
                                      Option.map((target) => ({ 'Mcp-Name': target })),
                                      Option.getOrUndefined,
                                  ),
                              },
                          },
                      )
                    : post(request, { headers: sessionHeaders })
            ).pipe(Effect.flatMap(messages));
        };
        const answer = (method: string, params?: Record.ReadonlyRecord<string, unknown>, id?: string | number) => Effect.flatMap(call(method, params, id), (all) => Effect.fromNullishOr(all.at(-1)));
        const tool = (name: string, args: Record.ReadonlyRecord<string, unknown> = {}, extra: Record.ReadonlyRecord<string, unknown> = {}) => answer(McpSchema.CallTool._tag, { name, arguments: args, ...extra });
        return { probe, post, messages, initialize, call, answer, tool, callTool: (name: string, args?: Record.ReadonlyRecord<string, unknown>, extra?: Record.ReadonlyRecord<string, unknown>) => tool(name, args, extra).pipe(Effect.flatMap(decodeCall), Effect.map(Struct.get('result'))) };
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SampleServer };
