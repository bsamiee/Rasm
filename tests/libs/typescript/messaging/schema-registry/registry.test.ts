import { once } from 'node:events';
import { createServer, type IncomingHttpHeaders, type IncomingMessage, type ServerResponse } from 'node:http';
import { text } from 'node:stream/consumers';
import { create } from '@bufbuild/protobuf';
import { TimestampSchema } from '@bufbuild/protobuf/wkt';
import { Compatibility, FieldEncryptionExecutor, LocalKmsDriver, RuleMode, SubjectNameStrategyType } from '@confluentinc/schemaregistry';
import { assert, it, layer, type Vitest } from '@effect/vitest';
import { assertInstanceOf, assertNone } from '@effect/vitest/utils';
import type { SchemaFormat } from '@rasm/schema-registry/format';
import { AvroSchemaFormat } from '@rasm/schema-registry/formats/avro';
import { JsonSchemaFormat } from '@rasm/schema-registry/formats/json';
import { ProtobufSchemaFormat } from '@rasm/schema-registry/formats/protobuf';
import { SchemaRegistry } from '@rasm/schema-registry/registry';
import { ApicurioWireFormat } from '@rasm/schema-registry/wire-formats/apicurio';
import { ConfluentWireFormat } from '@rasm/schema-registry/wire-formats/confluent';
import { Array, Cause, Config, Context, Deferred, Effect, FiberSet, Layer, Number, Option, Redacted, Ref, Result, Schedule, Schema, SchemaIssue } from 'effect';
import { FetchHttpClient, Headers, HttpClient, HttpClientError, HttpTraceContext } from 'effect/http';
import { TestClock } from 'effect/testing';
import { GenericContainer, Wait } from 'testcontainers';
import manifest from '#/package.json' with { type: 'json' };

// --- [VALUES] --------------------------------------------------------------------------

const PORT = 8081;

// --- [TYPES] ---------------------------------------------------------------------------

const Stock = Schema.Struct({ sku: Schema.String, count: Schema.Int.check(Schema.isGreaterThan(0)), warehouse: Schema.String });
const Order = Schema.Struct({ sku: Schema.String, quantity: Schema.FiniteFromString }).annotate({ title: 'Order' });

class Redpanda extends Context.Service<Redpanda, URL>()('@rasm/test-schema-registry/registry.test/Redpanda') {
    static readonly layer = Layer.effect(
        this,
        Effect.promise(() =>
            new GenericContainer(manifest.nx.metadata.docker.images.redpanda)
                .withCommand(['redpanda', 'start', '--mode', 'dev-container', '--smp', '1', '--schema-registry-addr', `0.0.0.0:${PORT}`])
                .withExposedPorts(PORT)
                .withWaitStrategy(Wait.forHttp('/subjects', PORT))
                .start(),
        ).pipe(
            Effect.acquireDisposable,
            Effect.map((container) => new URL(`http://${container.getHost()}:${container.getMappedPort(PORT)}`)),
        ),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

const overHttp = Redpanda.pipe(
    Effect.map((url) => SchemaRegistry.layer({ urls: [url], retrySchedule: Schedule.recurs(0) })),
    Layer.unwrap,
    Layer.provide(FetchHttpClient.layer),
);

const exchange = Effect.fnUntraced(function* <A>(format: SchemaFormat<A>, topic: string, value: A, options?: Parameters<SchemaRegistry['Service']['codec']>[1]) {
    const registry = yield* SchemaRegistry;
    const codec = yield* registry.codec(format, { autoRegisterSchemas: true, subjectNameStrategyType: SubjectNameStrategyType.TOPIC, ...options });
    const sent = yield* codec.encode(topic, value, { trace: 'held' });
    assert.deepStrictEqual(yield* codec.decode(topic, sent.payload, sent.headers), value);
    return sent;
});

const encodeBody = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));
const respond = Effect.fnUntraced(function* (answer: (path: string, asked: number, body: string) => { readonly status?: number; readonly body: unknown } | undefined) {
    const requests = yield* Ref.make(Array.empty<{ readonly path: string; readonly authorization: string | undefined; readonly headers: IncomingHttpHeaders; readonly body: string }>());
    const abandoned = yield* Deferred.make<string>();
    const run = yield* FiberSet.makeRuntime<never>();
    const handle = Effect.fnUntraced(function* (request: IncomingMessage, response: ServerResponse) {
        const { url = '', headers } = request;
        const body = yield* Effect.promise(() => text(request));
        const earlier = yield* Ref.getAndUpdate(requests, Array.append({ path: url, authorization: headers.authorization, headers, body }));
        const answered = answer(url, earlier.filter(({ path }) => path === url).length, body);
        yield* answered === undefined ? Effect.promise((signal) => once(response, 'close', { signal })).pipe(Effect.andThen(Deferred.succeed(abandoned, url))) : Effect.sync(() => response.writeHead(answered.status ?? 200, { 'content-type': 'application/json' }).end(encodeBody(answered.body)));
    });
    const server = yield* Effect.acquireDisposable(
        Effect.sync(() =>
            createServer((request, response) => {
                run(handle(request, response));
            }),
        ),
    );
    yield* Effect.promise((signal) => once(server.listen(0, '127.0.0.1'), 'listening', { signal }));
    const { port } = yield* Schema.decodeUnknownEffect(Schema.Struct({ port: Schema.Port }))(server.address());
    return { requests: Ref.get(requests), abandoned: Deferred.await(abandoned), url: new URL(`http://127.0.0.1:${port}`) };
});
const connect = (options: Parameters<typeof SchemaRegistry.layer>[0]) => Config.succeed(options).pipe(SchemaRegistry.layerConfig, Layer.provide(FetchHttpClient.layer), Layer.build, Effect.map(Context.get(SchemaRegistry)));

// --- [FIXTURES] ------------------------------------------------------------------------

const record = (...fields: readonly { readonly name: string; readonly type: string; readonly default?: string }[]) => new AvroSchemaFormat(Schema.Unknown, { definition: { type: 'record', name: 'Stock', fields: [...fields] } });
const initial = record({ name: 'sku', type: 'string' });
const extended = record({ name: 'sku', type: 'string' }, { name: 'warehouse', type: 'string', default: 'central' });
const breaking = record({ name: 'sku', type: 'string' }, { name: 'count', type: 'long' });

const metadata = { properties: { retention: 'monthly' } };
const stock = { count: 9, sku: 'w-9', warehouse: 'south' };
const avro = new AvroSchemaFormat(Stock, {
    metadata,
    definition: {
        type: 'record',
        name: 'Stock',
        namespace: 'audit',
        fields: [
            { name: 'count', type: 'long' },
            { name: 'sku', type: 'string' },
            { name: 'warehouse', type: 'string' },
        ],
    },
});
const json = new JsonSchemaFormat(Order, { metadata });
const row = <A>(name: string, format: SchemaFormat<A>, { value, ...stated }: { readonly record: string; readonly value: A; readonly body: string }) => ({ name, format, ...stated, send: (topic: string, options?: Parameters<SchemaRegistry['Service']['codec']>[1]) => exchange(format, topic, value, options) });
const records = [
    row('Avro', avro, { record: 'audit.Stock', value: stock, body: '1206772d390a736f757468' }),
    row('JSON', json, { record: 'Order', value: { sku: 'p-9', quantity: 15 }, body: new TextEncoder().encode('{"sku":"p-9","quantity":"15"}').toHex() }),
    row('Protobuf', new ProtobufSchemaFormat(TimestampSchema, { metadata }), { record: 'google.protobuf.Timestamp', value: create(TimestampSchema, { seconds: 19n, nanos: 250_000_000 }), body: '0008131080e59a77' }),
];

// --- [TESTS] ---------------------------------------------------------------------------

const exchanges = (methods: Vitest.MethodsNonLive<SchemaRegistry>) => {
    methods.effect.each(records)(
        'registers the schema $name states and frames its message under that ID',
        Effect.fnUntraced(function* ({ name, body, send }) {
            const { payload } = yield* send(`framed-${name}`);
            const held = yield* SchemaRegistry.use(({ call }) => call(`framed-${name}-value`, (client, subject) => client.getLatestSchemaMetadata(subject)));
            assert.strictEqual(payload.toHex(), `00${(held.id ?? 0).toString(16).padStart(8, '0')}${body}`);
            assert.deepStrictEqual(held.metadata, metadata);
        }),
    );

    methods.effect.each(records)(
        'names the subject of a record strategy after the record $name states',
        Effect.fnUntraced(function* ({ name, record: stated, send }) {
            yield* send(`named-${name}`, { subjectNameStrategyType: SubjectNameStrategyType.TOPIC_RECORD });
            assert.deepStrictEqual(yield* SchemaRegistry.use(({ call }) => call(`named-${name}-${stated}`, (client, subject) => client.getAllVersions(subject))), [1]);
        }),
    );

    methods.effect.each([
        { name: 'Confluent headers', wireFormat: new ConfluentWireFormat('header') },
        { name: 'Apicurio IDs of eight bytes', wireFormat: new ApicurioWireFormat({ width: 8 }) },
        { name: 'Apicurio headers', wireFormat: new ApicurioWireFormat({ placement: 'header' }) },
    ])(
        'exchanges messages under $name that name the schema, beside the headers it was given',
        Effect.fnUntraced(function* ({ name, wireFormat }) {
            const { payload, headers } = yield* exchange(avro, name, stock, { wireFormat });
            const { id = 0, guid, payload: body } = Result.getOrThrow(wireFormat.decode(name, payload, { headers }));
            const { schema } = yield* SchemaRegistry.use(({ call }) => call(name, (client) => (guid === undefined ? client.getBySubjectAndId('', id) : client.getByGuid(guid))));
            assert.deepStrictEqual([body.toHex(), headers['trace'], schema], ['1206772d390a736f757468', 'held', avro.info.schema]);
        }),
    );

    methods.effect(
        'refuses a message the wire schema allows and the domain does not, at its field',
        Effect.fnUntraced(function* () {
            const { codec } = yield* SchemaRegistry;
            const producer = yield* codec(new JsonSchemaFormat(Schema.toEncoded(Order)), { autoRegisterSchemas: true });
            const consumer = yield* codec(new JsonSchemaFormat(Order));
            const { payload } = yield* producer.encode('refused', { sku: 'x-1', quantity: 'not numeric' });
            const failure = yield* Effect.flip(consumer.decode('refused', payload));
            assertInstanceOf(failure, Schema.SchemaError);
            assert.deepStrictEqual(
                formatIssue(failure.issue).issues.map(({ path }) => path),
                [['quantity']],
            );
        }),
    );

    methods.effect(
        'finds no subject once it is deleted',
        Effect.fnUntraced(function* () {
            const { register, call } = yield* SchemaRegistry;
            yield* register('deleted-value', initial);
            yield* call('deleted-value', (client, subject) => client.deleteSubject(subject, false));
            const failure = yield* Effect.flip(call('deleted-value', (client, subject) => client.getLatestSchemaMetadata(subject)));
            assert.strictEqual(failure.reason._tag, 'NotFound');
        }),
    );
};

layer(SchemaRegistry.layerMemory())('SchemaRegistry in memory', exchanges);

layer(Redpanda.layer)('Redpanda', (server) => {
    server.layer(overHttp)('SchemaRegistry over HTTP', (methods) => {
        exchanges(methods);

        methods.effect(
            'takes any first schema, then those readers of the last one can follow, and refuses one they cannot',
            Effect.fnUntraced(function* () {
                const { register, isCompatible, call } = yield* SchemaRegistry;
                assert.isTrue(yield* isCompatible('evolved-value', initial));
                yield* register('evolved-value', initial);
                yield* call('evolved-value', (client, subject) => client.updateConfig(subject, { compatibility: Compatibility.BACKWARD }));
                assert.deepStrictEqual([yield* isCompatible('evolved-value', extended), yield* isCompatible('evolved-value', breaking), yield* isCompatible('evolved-value', extended, 1)], [true, false, true]);
                assert.strictEqual((yield* Effect.flip(isCompatible('evolved-value', extended, 7))).reason._tag, 'NotFound');
                assert.strictEqual((yield* Effect.flip(register('evolved-value', breaking))).reason._tag, 'Incompatible');
                yield* register('evolved-value', extended);
                assert.deepStrictEqual(yield* call('evolved-value', (client, subject) => client.getAllVersions(subject)), [1, 2]);
            }),
        );

        methods.effect(
            'refuses a definition its format does not allow as InvalidSchema',
            Effect.fnUntraced(function* () {
                const failure = yield* Effect.flip(SchemaRegistry.use(({ register }) => register('invalid-value', record({ name: 'sku', type: 'undeclared' }))));
                assert.strictEqual(failure.reason._tag, 'InvalidSchema');
            }),
        );
    });

    server.effect(
        'asks the registry about a schema once, however many messages follow',
        Effect.fnUntraced(function* () {
            const asked = yield* Ref.make(0);
            const counted = HttpClient.HttpClient.pipe(Effect.map(HttpClient.tapRequest(() => Ref.update(asked, Number.increment))), Layer.effect(HttpClient.HttpClient), Layer.provide(FetchHttpClient.layer));
            const registry = yield* SchemaRegistry.make({ urls: [yield* Redpanda] }).pipe(Effect.provide(counted));
            const { encode, decode } = yield* registry.codec(avro, { autoRegisterSchemas: true });
            const send = Effect.flatMap(encode('counted', stock), ({ payload }) => decode('counted', payload));
            yield* send;
            const first = yield* Ref.get(asked);
            yield* Effect.replicateEffect(send, 50, { discard: true });
            assert.strictEqual(yield* Ref.get(asked), first);
        }),
    );
});

const cluster = { logicalCluster: 'lsrc-1', identityPoolIds: ['pool-1', 'pool-2'] };
const secret = Redacted.make('secret');

it.live.each([
    { credentials: () => ({ _tag: 'Basic' as const, username: 'reader', password: secret }), signed: 'Basic cmVhZGVyOnNlY3JldA==', granted: undefined },
    { credentials: () => ({ _tag: 'Token' as const, token: secret }), signed: 'Bearer secret', granted: undefined },
    { credentials: (issuer: URL) => ({ _tag: 'OAuth' as const, issuer, clientId: 'app', clientSecret: secret, scope: 'schemas' }), signed: 'Bearer granted', granted: { path: '/token', authorization: 'Basic YXBwOnNlY3JldA==', body: 'grant_type=client_credentials&scope=schemas' } },
    { credentials: (issuer: URL) => ({ _tag: 'AzureManagedIdentity' as const, issuer, parameters: { resource: 'api://registry' } }), signed: 'Bearer granted', granted: { path: '/token?resource=api%3A%2F%2Fregistry', authorization: undefined, body: '' } },
])(
    'signs each request with the credentials behind $signed, asking an issuer for its token once',
    Effect.fnUntraced(function* ({ credentials, signed, granted }) {
        const { requests, url } = yield* respond((path) => ({ body: path.startsWith('/token') ? { access_token: 'granted', expires_in: '3600' } : { id: 431 } }));
        const { register } = yield* connect({ urls: [url], cluster, credentials: credentials(new URL('/token', url)) });
        yield* Effect.all([register('river/ledger', initial, { normalize: true }), register('lake', initial)], { concurrency: 'unbounded' });
        const seen = (yield* requests).map(({ path, authorization, body, headers }) => ({ path, authorization, body, sent: [headers['target-sr-cluster'], headers['confluent-identity-pool-id']] }));
        assert.deepStrictEqual(
            seen.filter(({ path }) => path.startsWith('/token')),
            Array.fromNullishOr(granted).map((asked) => ({ ...asked, sent: [undefined, undefined] })),
        );
        assert.sameDeepMembers(
            seen.filter(({ path }) => path.startsWith('/subjects')).map(({ body: _, ...rest }) => rest),
            ['/subjects/river%2Fledger/versions?normalize=true', '/subjects/lake/versions?normalize=false'].map((path) => ({ path, authorization: signed, sent: ['lsrc-1', 'pool-1,pool-2'] })),
        );
    }),
);

it.live.each([
    { status: 401, body: { error: 'invalid_client' }, expected: 'AccessDenied' },
    { status: 400, body: { error: 'invalid_scope' }, expected: 'AccessDenied' },
    { status: 200, body: { error: 'no token here' }, expected: 'Configuration' },
])(
    'reads a $status answer of the issuer as $expected naming the issuer, asking it once and the registry never',
    Effect.fnUntraced(function* ({ status, body, expected }) {
        const { requests, url } = yield* respond(() => ({ status, body }));
        const issuer = new URL('/token', url);
        const { register } = yield* connect({ urls: [url], credentials: { _tag: 'OAuth', issuer, clientId: 'app', clientSecret: secret } });
        const failure = yield* Effect.flip(register('ledger', initial));
        assert.deepStrictEqual([failure.reason, failure.subject, (yield* requests).map(({ path }) => path)], [{ _tag: expected }, issuer.href, ['/token']]);
    }),
);

it.effect(
    'renews a token once four fifths of its lifetime are over',
    Effect.fnUntraced(function* () {
        const { requests, url } = yield* respond((path, asked) => ({ body: path === '/token' ? { access_token: `granted-${asked}`, expires_in: 100 } : { id: 1 } }));
        const { call } = yield* connect({ urls: [url], credentials: { _tag: 'OAuth', issuer: new URL('/token', url), clientId: 'app', clientSecret: secret } });
        const ask = call('ledger', (client) => client.getAllSubjects());
        yield* ask;
        yield* TestClock.adjust('79 seconds');
        yield* ask;
        yield* TestClock.adjust('1 second');
        yield* ask;
        assert.deepStrictEqual(
            (yield* requests).filter(({ path }) => path === '/subjects').map(({ authorization }) => authorization),
            ['Bearer granted-0', 'Bearer granted-0', 'Bearer granted-1'],
        );
    }),
);

it.live(
    'asks again after an outage of the registry or of the issuer, on the schedule it was given',
    Effect.fnUntraced(function* () {
        const { requests, url } = yield* respond((path, asked) => (asked === 0 ? { status: 503, body: {} } : { body: path === '/token' ? { access_token: 'granted' } : { id: 1 } }));
        const { register } = yield* connect({ urls: [url], retrySchedule: Schedule.recurs(2), credentials: { _tag: 'OAuth', issuer: new URL('/token', url), clientId: 'app', clientSecret: secret } });
        assert.strictEqual((yield* register('ledger', initial)).id, 1);
        assert.deepStrictEqual(
            (yield* requests).map(({ path }) => path),
            ['/token', '/token', '/subjects/ledger/versions?normalize=false', '/subjects/ledger/versions?normalize=false'],
        );
    }),
);

it.live(
    'keeps the keys of an encrypted field in the key registry beside the schemas, under the same credentials',
    Effect.fnUntraced(function* () {
        const { requests, url } = yield* respond((path, asked, body) =>
            path.startsWith('/dek-registry') && asked === 0 && body === '' ? { status: 404, body: { error_code: 40_470, message: 'Key not found' } } : { body: { id: 1, kekName: 'orders', ts: 0, ...(body.startsWith('{') && Schema.decodeSync(Schema.fromJsonString(Schema.JsonObject))(body)) } },
        );
        const order = Schema.Struct({ card: Schema.String.annotate({ 'confluent:tags': ['PII'] }) });
        const params = { 'encrypt.kek.name': 'orders', 'encrypt.kms.type': 'local-kms', 'encrypt.kms.key.id': 'orders-key' };
        const format = new JsonSchemaFormat(order, { ruleSet: { domainRules: [{ name: 'card', kind: 'TRANSFORM', mode: RuleMode.WRITEREAD, type: 'ENCRYPT', tags: ['PII'], params }] } });
        const { codec } = yield* connect({ urls: [url], credentials: { _tag: 'Token', token: secret }, rules: { encryption: [FieldEncryptionExecutor], kms: [LocalKmsDriver], config: { secret } } });
        const { encode } = yield* codec(format, { autoRegisterSchemas: true, subjectNameStrategyType: SubjectNameStrategyType.TOPIC });
        const { payload } = yield* encode('orders', { card: '4111' });
        assert.notInclude(new TextDecoder().decode(payload), '4111');
        assert.deepStrictEqual(
            (yield* requests).map(({ path, authorization }) => [path.split('?')[0], authorization]),
            ['/subjects/orders-value/versions', '/dek-registry/v1/keks/orders', '/dek-registry/v1/keks', '/dek-registry/v1/keks/orders/deks/orders-value/versions/1', '/dek-registry/v1/keks/orders/deks/orders-value'].map((path) => [path, 'Bearer secret']),
        );
    }),
);

it.live(
    'ends the request of a call that is interrupted',
    Effect.fnUntraced(function* () {
        const { abandoned, url } = yield* respond(() => undefined);
        const { register } = yield* connect({ urls: [url] });
        assertNone(yield* register('ledger', initial).pipe(Effect.timeoutOption('100 millis')));
        assert.strictEqual(yield* abandoned, '/subjects/ledger/versions?normalize=false');
    }),
);

it.live(
    'traces a request under the operation that made it',
    Effect.fnUntraced(function* () {
        const { requests, url } = yield* respond(() => ({ body: { id: 1 } }));
        const { register } = yield* connect({ urls: [url] });
        const trace = yield* Effect.withSpan(
            Effect.andThen(
                register('ledger', initial),
                Effect.map(Effect.currentSpan, ({ traceId }) => traceId),
            ),
            'caller',
        );
        assert.deepStrictEqual(
            (yield* requests).map(({ headers }) => Option.map(HttpTraceContext.fromHeaders(Headers.fromInput(headers)), ({ traceId }) => traceId)),
            [Option.some(trace)],
        );
    }),
);

it.live.each([
    { status: 401, errorCode: 401, expected: 'AccessDenied' },
    { status: 403, errorCode: 40_301, expected: 'AccessDenied' },
    { status: 422, errorCode: 42_201, expected: 'InvalidSchema' },
    { status: 422, errorCode: 42_205, expected: 'Rejected' },
    { status: 501, errorCode: 50_101, expected: 'Rejected' },
    { status: 429, errorCode: 42_901, expected: 'Unavailable' },
    { status: 503, errorCode: 50_001, expected: 'Unavailable' },
    { status: 502, errorCode: undefined, expected: 'Unavailable' },
])(
    'reads a $status answer as $expected, holding the error code it states',
    Effect.fnUntraced(function* ({ status, errorCode, expected }) {
        const { url } = yield* respond(() => ({ status, body: { error_code: errorCode, message: 'refused' } }));
        const { register } = yield* connect({ urls: [url], retrySchedule: Schedule.recurs(0) });
        const failure = yield* Effect.flip(register('orders-value', initial));
        assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: expected, ...(errorCode !== undefined && { errorCode }) }, 'orders-value']);
    }),
);

it.live(
    'reports a transport timeout as Unavailable without an error code',
    Effect.fnUntraced(function* () {
        const failing = Layer.succeed(
            HttpClient.HttpClient,
            HttpClient.make((request) => Effect.fail(new HttpClientError.HttpClientError({ reason: new HttpClientError.TransportError({ request, cause: new Cause.TimeoutError() }) }))),
        );
        const failure = yield* SchemaRegistry.use(({ register }) => register('orders-value', initial)).pipe(Effect.provide(SchemaRegistry.layer({ urls: [new URL('https://registry.invalid')], retrySchedule: Schedule.recurs(0) }).pipe(Layer.provide(failing))), Effect.flip);
        assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Unavailable' }, 'orders-value']);
    }),
);

it.effect(
    'refuses a fractional cache capacity as Configuration naming the registry',
    Effect.fnUntraced(function* () {
        const failure = yield* SchemaRegistry.layer({ urls: [new URL('https://registry.invalid')], cacheCapacity: 1.5 }).pipe(Layer.provide(FetchHttpClient.layer), Layer.build, Effect.scoped, Effect.flip);
        assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Configuration' }, 'https://registry.invalid/']);
    }),
);
