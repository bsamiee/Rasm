import { once } from 'node:events';
import { createServer } from 'node:http';
import { create } from '@bufbuild/protobuf';
import { TimestampSchema } from '@bufbuild/protobuf/wkt';
import { Compatibility, SubjectNameStrategyType } from '@confluentinc/schemaregistry';
import { assert, it, layer, type Vitest } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import type { SchemaFormat } from '@rasm/schema-registry/format';
import { AvroSchemaFormat } from '@rasm/schema-registry/formats/avro';
import { JsonSchemaFormat } from '@rasm/schema-registry/formats/json';
import { ProtobufSchemaFormat } from '@rasm/schema-registry/formats/protobuf';
import { SchemaRegistry } from '@rasm/schema-registry/registry';
import { ApicurioWireFormat } from '@rasm/schema-registry/wire-formats/apicurio';
import { ConfluentWireFormat } from '@rasm/schema-registry/wire-formats/confluent';
import { Array, Cause, Config, ConfigProvider, Context, Effect, Layer, MutableRef, Number, Redacted, Ref, Result, Schema, SchemaIssue } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientError } from 'effect/http';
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
    Effect.map((url) => SchemaRegistry.layer({ urls: [url], maxRetries: 0 })),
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
const respond = Effect.fnUntraced(function* (answer: (path: string) => { readonly status?: number; readonly body: unknown }) {
    const requests = MutableRef.make(Array.empty<{ readonly path: string; readonly authorization: string | undefined; readonly cluster: unknown; readonly pool: unknown }>());
    const server = yield* Effect.acquireDisposable(
        Effect.sync(() =>
            createServer(({ url = '', headers }, response) => {
                MutableRef.update(requests, Array.append({ path: url, authorization: headers.authorization, cluster: headers['target-sr-cluster'], pool: headers['confluent-identity-pool-id'] }));
                const { status = 200, body } = answer(url);
                response.writeHead(status, { 'content-type': 'application/json' }).end(encodeBody(body));
            }),
        ),
    );
    yield* Effect.promise(() => once(server.listen(0, '127.0.0.1'), 'listening'));
    const { port } = yield* Schema.decodeUnknownEffect(Schema.Struct({ port: Schema.Port }))(server.address());
    return { requests, url: new URL(`http://127.0.0.1:${port}`) };
});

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

layer(Redpanda.layer, { timeout: '5 minutes' })('Redpanda', (server) => {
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

it.live.each([
    { credentials: { _tag: 'Basic' as const, username: 'reader', password: Redacted.make('pass') }, sent: { authorization: 'Basic cmVhZGVyOnBhc3M=', cluster: undefined, pool: undefined } },
    { credentials: { _tag: 'Token' as const, token: Redacted.make('issued'), logicalCluster: 'lsrc-1' }, sent: { authorization: 'Bearer issued', cluster: 'lsrc-1', pool: undefined } },
    { credentials: { _tag: 'OAuth' as const, clientId: 'app', clientSecret: Redacted.make('secret'), scope: 'schemas', logicalCluster: 'lsrc-1', identityPoolIds: ['pool-1', 'pool-2'] }, sent: { authorization: 'Bearer granted', cluster: 'lsrc-1', pool: 'pool-1,pool-2' } },
])(
    'signs each request with $credentials._tag credentials, under a path that keeps the subject whole',
    Effect.fnUntraced(function* ({ credentials, sent }) {
        const { requests, url } = yield* respond((path) => ({ body: path === '/token' ? { access_token: 'granted', expires_in: 3600 } : { id: 431 } }));
        const registry = SchemaRegistry.layerConfig(Config.all({ urls: Config.map(Config.URL('REGISTRY_URL'), (held) => [held] as const), credentials: Config.succeed(credentials._tag === 'OAuth' ? { ...credentials, issuer: new URL('/token', url) } : credentials) })).pipe(
            Layer.provide(FetchHttpClient.layer),
            Layer.provide(ConfigProvider.layer(ConfigProvider.fromUnknown({ REGISTRY_URL: url.href }))),
        );
        assert.strictEqual((yield* SchemaRegistry.use(({ register }) => register('river/ledger', initial, { normalize: true })).pipe(Effect.provide(registry))).id, 431);
        assert.deepStrictEqual(requests.pipe(MutableRef.get, Array.last), Array.last([{ path: '/subjects/river%2Fledger/versions?normalize=true', ...sent }]));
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
] as const)(
    'reads a $status answer as $expected, holding its error code',
    Effect.fnUntraced(function* ({ status, errorCode, expected }) {
        const { url } = yield* respond(() => ({ status, body: { error_code: errorCode, message: 'refused' } }));
        const failure = yield* SchemaRegistry.use(({ register }) => register('orders-value', initial)).pipe(Effect.provide(SchemaRegistry.layer({ urls: [url], maxRetries: 0 }).pipe(Layer.provide(FetchHttpClient.layer))), Effect.flip);
        assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: expected, errorCode }, 'orders-value']);
    }),
);

it.live(
    'reports a transport timeout as Unavailable without an error code',
    Effect.fnUntraced(function* () {
        const failing = Layer.succeed(
            HttpClient.HttpClient,
            HttpClient.make((request) => Effect.fail(new HttpClientError.HttpClientError({ reason: new HttpClientError.TransportError({ request, cause: new Cause.TimeoutError() }) }))),
        );
        const failure = yield* SchemaRegistry.use(({ register }) => register('orders-value', initial)).pipe(Effect.provide(SchemaRegistry.layer({ urls: [new URL('https://registry.invalid')], maxRetries: 0 }).pipe(Layer.provide(failing))), Effect.flip);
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
