import { layerFetch } from '@effect/platform-node/NodeHttpClient';
import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { RpcError } from '@rasm/rpc/errors';
import { Array, Context, Duration, Effect, ErrorReporter, Layer, MutableRef, Number, Schema, Struct } from 'effect';
import { HttpRouter, HttpServer } from 'effect/http';
import { OpenRpc, Rpc, RpcClient, RpcGroup, RpcSerialization, RpcServer } from 'effect/rpc';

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
    { _tag: 'Unauthorized', detail: 'expired token' },
    { _tag: 'Forbidden' },
    { _tag: 'NotFound', resource: 'item-7' },
    { _tag: 'InvalidArgument', detail: 'negative count' },
    { _tag: 'DeadlineExceeded', duration: Duration.millis(250) },
    { _tag: 'RateLimited', retryAfter: Duration.seconds(5) },
    { _tag: 'Unavailable', retryAfter: Duration.seconds(8) },
] as const)(
    'a strict JSON-RPC client reads back $_tag with all it holds',
    Effect.fnUntraced(function* (reason) {
        const failed = RpcError.of(reason, 'find');
        const strict = RpcSerialization.layerJsonRpc({ strict: true });
        const routes = RpcServer.layerHttp({ group: Catalog, path: '/rpc', protocol: 'http' }).pipe(Layer.provide([Catalog.toLayer({ find: () => failed }), strict]));
        const { address } = Context.get(yield* HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerTest), Layer.build), HttpServer.HttpServer);
        const protocol = yield* RpcClient.layerProtocolHttp({ url: `${HttpServer.formatAddress(address)}/rpc` }).pipe(Layer.provide([layerFetch, strict]), Layer.build);
        const client = yield* Catalog.pipe(RpcClient.make, Effect.provide(protocol));
        assert.deepStrictEqual(yield* Effect.flip(client.find()), failed);
    }),
);

it('gives each reason its own code in the range JSON-RPC 2.0 reserves for servers, or its invalid params code', () => {
    const codes = OpenRpc.fromRpcGroup(Catalog, { info: { title: 'Catalog', version: '1.0.0' } }).methods.flatMap(({ errors = [] }) => errors.map(({ code }) => code));
    assert.lengthOf(new Set(codes), Struct.keys(RpcError.fields.reason.cases).length);
    assert.isTrue(codes.filter((code) => code !== -32_602).every(Number.between({ minimum: -32_099, maximum: -32_000 })));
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
