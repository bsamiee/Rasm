import { layerFetch } from '@effect/platform-node/NodeHttpClient';
import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { RpcError } from '@rasm/rpc/errors';
import { Array, Context, Duration, Effect, ErrorReporter, Layer, MutableRef, Number, Predicate, Schema, Struct } from 'effect';
import { HttpBody, HttpClient, HttpIncomingMessage, HttpRouter, HttpServer } from 'effect/http';
import { OpenRpc, Rpc, RpcClient, RpcGroup, RpcSerialization, RpcServer } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

const ErrorResponse = Schema.Struct({ error: Schema.Struct({ code: Schema.Int, message: Schema.String, data: Schema.Struct({ message: Schema.optionalKey(Schema.String) }) }) });

// --- [FIXTURES] ------------------------------------------------------------------------

const Catalog = RpcGroup.make(Rpc.make('find', { error: RpcError.JsonRpc }));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'round-trips its wire form, sends no cause of its own and drops the one a peer adds',
    Effect.fnUntraced(function* () {
        const codec = Schema.toCodecJson(RpcError);
        const wire = { _tag: 'RpcError', subject: 'jobs.run', message: 'jobs.run: deadline exceeded (250ms)', reason: { _tag: 'DeadlineExceeded', duration: { _tag: 'Millis', value: 250 } } } as const;
        const decoded = yield* Schema.decodeEffect(codec)({ ...wire, cause: { message: 'internal diagnostic' } });
        assert.deepStrictEqual(decoded.reason, { _tag: 'DeadlineExceeded', duration: Duration.millis(250) });
        assert.isUndefined(decoded.cause);
        assert.deepStrictEqual(yield* Schema.encodeEffect(codec)(RpcError.of(decoded.reason, decoded.subject, new Error('internal diagnostic'))), wire);
    }),
);

it.live.each([
    { reason: { _tag: 'Unauthorized', detail: 'expired token' }, code: -32_001, title: 'Unauthorized', text: 'find: unauthorized (expired token)' },
    { reason: { _tag: 'Forbidden' }, code: -32_003, title: 'Forbidden', text: 'find: forbidden' },
    { reason: { _tag: 'NotFound', resource: 'item-7' }, code: -32_004, title: 'Not Found', text: 'find: not found (item-7)' },
    { reason: { _tag: 'InvalidArgument', detail: 'negative count' }, code: -32_602, title: 'Invalid Argument', text: 'find: invalid argument (negative count)' },
    { reason: { _tag: 'DeadlineExceeded', duration: Duration.millis(250) }, code: -32_054, title: 'Deadline Exceeded', text: 'find: deadline exceeded (250ms)' },
    { reason: { _tag: 'RateLimited', retryAfter: Duration.seconds(5) }, code: -32_029, title: 'Rate Limited', text: 'find: rate limited (5s)' },
    { reason: { _tag: 'Unavailable', retryAfter: Duration.seconds(8) }, code: -32_053, title: 'Unavailable', text: 'find: unavailable (8s)' },
] as const)(
    'a strict JSON-RPC client reads back $reason._tag with all it holds, and a client of any language its code, title and text',
    Effect.fnUntraced(function* ({ reason, code, title, text }) {
        const failed = RpcError.of(reason, 'find');
        const strict = RpcSerialization.layerJsonRpc({ strict: true });
        const routes = RpcServer.layerHttp({ group: Catalog, path: '/rpc', protocol: 'http' }).pipe(Layer.provide([Catalog.toLayer({ find: () => failed }), strict]));
        const served = yield* HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerTest), Layer.build);
        const protocol = yield* RpcClient.layerProtocolHttp({ url: `${HttpServer.formatAddress(Context.get(served, HttpServer.HttpServer).address)}/rpc` }).pipe(Layer.provide([layerFetch, strict]), Layer.build);
        const client = yield* Catalog.pipe(RpcClient.make, Effect.provide(protocol));
        assert.deepStrictEqual(yield* Effect.flip(client.find()), failed);
        const { error } = yield* Context.get(served, HttpClient.HttpClient)
            .post('/rpc', { body: HttpBody.text('{"jsonrpc":"2.0","id":1,"method":"find"}', 'application/json') })
            .pipe(Effect.flatMap(HttpIncomingMessage.schemaBodyJson(ErrorResponse)));
        assert.deepStrictEqual(error, { code, message: title, data: { message: text } });
    }),
);

it('gives each reason its own code in the range JSON-RPC 2.0 reserves for servers, or its invalid params code', () => {
    const codes = OpenRpc.fromRpcGroup(Catalog, { info: { title: 'Catalog', version: '1.0.0' } }).methods.flatMap(({ errors = [] }) => errors.map(({ code }) => code));
    assert.lengthOf(new Set(codes), Struct.keys(RpcError.fields.reason.cases).length);
    assert.deepStrictEqual(codes.filter(Predicate.not(Number.between({ minimum: -32_099, maximum: -32_000 }))), [-32_602]);
});

it.effect(
    'reports faults of the server and not mistakes of the caller',
    Effect.fnUntraced(function* () {
        const reported = MutableRef.make<readonly Error[]>([]);
        const reporter = ErrorReporter.make(({ error }) => {
            MutableRef.update(reported, Array.append(error));
        });
        const faults = [RpcError.of({ _tag: 'Unavailable' }, 'jobs.run'), RpcError.of({ _tag: 'DeadlineExceeded', duration: Duration.seconds(1) }, 'jobs.run')];
        const mistakes = [RpcError.of({ _tag: 'NotFound' }, 'jobs.run'), RpcError.of({ _tag: 'InvalidArgument', detail: 'negative count' }, 'jobs.run'), RpcError.of({ _tag: 'Unauthorized' }, 'jobs.run'), RpcError.of({ _tag: 'RateLimited', retryAfter: Duration.seconds(1) }, 'jobs.run')];
        yield* Effect.forEach([...mistakes, ...faults], (error) => Effect.fail(error).pipe(Effect.withErrorReporting, Effect.ignore)).pipe(Effect.provide(ErrorReporter.layer([reporter])));
        assert.deepStrictEqual(MutableRef.get(reported).map(Struct.get('message')), faults.map(Struct.get('message')));
    }),
);
