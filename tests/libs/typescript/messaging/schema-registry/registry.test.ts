import { once } from 'node:events';
import { createServer, type IncomingHttpHeaders, type IncomingMessage, type ServerResponse } from 'node:http';
import { text } from 'node:stream/consumers';
import { create, fromJson } from '@bufbuild/protobuf';
import { FieldDescriptorProto_Label, FieldDescriptorProto_Type, TimestampSchema } from '@bufbuild/protobuf/wkt';
import { Compatibility, FieldEncryptionExecutor, LocalKmsDriver, RuleMode, SubjectNameStrategyType } from '@confluentinc/schemaregistry';
import { assert, it, layer, type Vitest } from '@effect/vitest';
import { assertInstanceOf, assertNone } from '@effect/vitest/utils';
import { SchemaRegistryError } from '@rasm/schema-registry/errors';
import type { SchemaFormat } from '@rasm/schema-registry/format';
import { AvroSchemaFormat } from '@rasm/schema-registry/formats/avro';
import { JsonSchemaFormat } from '@rasm/schema-registry/formats/json';
import { ProtobufSchemaFormat } from '@rasm/schema-registry/formats/protobuf';
import { SchemaRegistry } from '@rasm/schema-registry/registry';
import { ApicurioWireFormat } from '@rasm/schema-registry/wire-formats/apicurio';
import { ConfluentWireFormat } from '@rasm/schema-registry/wire-formats/confluent';
import { Arbitrary, Array, Cause, Config, Context, Deferred, Effect, FiberSet, Layer, MutableRef, Number, Option, Predicate, Redacted, Ref, Result, Schedule, Schema, SchemaIssue, Struct } from 'effect';
import { FetchHttpClient, Headers, HttpClient, HttpClientError, HttpTraceContext } from 'effect/http';
import { TestClock } from 'effect/testing';
import { GenericContainer, Network, Wait } from 'testcontainers';
import manifest from '#/package.json' with { type: 'json' };
import { protoFile } from '#/proto-file';

// --- [VALUES] --------------------------------------------------------------------------

const PORT = 8081;
const { images } = manifest.nx.metadata.docker;
const secret = Redacted.make('secret');
const encryption = { encryption: [FieldEncryptionExecutor], kms: [LocalKmsDriver], config: { secret } };

const changes = {
    Add: (fields: readonly Column[], _position: number, key: number) => [...fields, { key, name: `f${key}`, earlier: [], wide: false }],
    Drop: (fields: readonly Column[], position: number) => (fields.length > 1 ? Array.remove(fields, position) : fields),
    Rename: (fields: readonly Column[], position: number) => fields.map((field, index) => (index === position ? { ...field, name: `${field.name}x`, earlier: [...field.earlier, field.name] } : field)),
    Widen: (fields: readonly Column[], position: number) => fields.map((field, index) => (index === position ? { ...field, wide: true } : field)),
};

// --- [TYPES] ---------------------------------------------------------------------------

const Stock = Schema.Struct({ sku: Schema.String, count: Schema.Int.check(Schema.isGreaterThan(0)), warehouse: Schema.String });
const Order = Schema.Struct({ sku: Schema.String, quantity: Schema.FiniteFromString }).annotate({ title: 'Order' });
const Payment = Schema.Struct({ card: Schema.String });
const Priced = Schema.Struct({ sku: Schema.String, price: Schema.Struct({ cents: Schema.Int }) });

interface Column {
    readonly key: number;
    readonly name: string;
    readonly earlier: readonly string[];
    readonly wide: boolean;
}

const Step = Schema.TaggedUnion({ Evolve: { field: Schema.Natural, change: Schema.Literals(Struct.keys(changes)) }, Write: { writer: Schema.Natural, seed: Schema.Natural } });

class Registries extends Context.Service<Registries, { readonly redpanda: URL; readonly confluent: URL }>()('@rasm/test-schema-registry/registry.test/Registries') {
    static readonly layer = Layer.effect(
        this,
        Effect.gen(function* () {
            const network = yield* Effect.acquireDisposable(Effect.promise(() => new Network().start()));
            const start = (container: GenericContainer) =>
                Effect.promise(() => container.withNetwork(network).withExposedPorts(PORT).withWaitStrategy(Wait.forHttp('/subjects', PORT)).start()).pipe(
                    Effect.acquireDisposable,
                    Effect.map((started) => new URL(`http://${started.getHost()}:${started.getMappedPort(PORT)}`)),
                );
            const redpanda = yield* start(new GenericContainer(images.redpanda).withNetworkAliases('broker').withCommand(['redpanda', 'start', '--mode', 'dev-container', '--smp', '1', '--kafka-addr', '0.0.0.0:9092', '--advertise-kafka-addr', 'broker:9092', '--schema-registry-addr', `0.0.0.0:${PORT}`]));
            const confluent = yield* start(new GenericContainer(images.confluentSchemaRegistry).withEnvironment({ SCHEMA_REGISTRY_HOST_NAME: 'registry', SCHEMA_REGISTRY_KAFKASTORE_BOOTSTRAP_SERVERS: 'PLAINTEXT://broker:9092' }));
            return { redpanda, confluent };
        }),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

const overHttp = Registries.pipe(
    Effect.map(({ redpanda }) => SchemaRegistry.layer({ urls: [redpanda], retrySchedule: Schedule.recurs(0) })),
    Layer.unwrap,
    Layer.provide(FetchHttpClient.layer),
);

const exchange = Effect.fnUntraced(function* <A>(format: SchemaFormat<A>, topic: string, value: A, options?: Parameters<SchemaRegistry['Service']['codec']>[1]) {
    const registry = yield* SchemaRegistry;
    const codec = yield* registry.codec(format, { autoRegisterSchemas: true, subjectNameStrategyType: SubjectNameStrategyType.TOPIC, ...options });
    const encoded = yield* codec.encode(topic, value, { trace: 'held' });
    assert.deepStrictEqual(yield* codec.decode(topic, encoded.payload, encoded.headers), value);
    return encoded;
});

const lineage = <A>(name: string, formatOf: (columns: readonly Column[]) => SchemaFormat<A>, messageOf: (columns: readonly Column[], values: Readonly<Record<string, number>>) => A) => ({
    name,
    formatFor: (columns: readonly Column[]): Pick<SchemaFormat<unknown>, 'info'> => formatOf(columns),
    write: Effect.fnUntraced(function* (columns: readonly Column[], topic: string, values: Readonly<Record<string, number>>) {
        const { encode } = yield* SchemaRegistry.use(({ codec }) => codec(formatOf(columns), { subjectNameStrategyType: SubjectNameStrategyType.TOPIC }));
        return (yield* encode(topic, messageOf(columns, values))).payload;
    }),
    read: Effect.fnUntraced(function* (columns: readonly Column[], topic: string, payload: Uint8Array) {
        const { decode } = yield* SchemaRegistry.use(({ codec }) => codec(formatOf(columns), { subjectNameStrategyType: SubjectNameStrategyType.TOPIC }));
        const decodedRow: unknown = yield* decode(topic, payload);
        return columns.map(({ name: field }) => [field, Predicate.isObject(decodedRow) ? decodedRow[field] : undefined]);
    }),
});

const encodeBody = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));
const respond = Effect.fnUntraced(function* (answer: (path: string, requestCount: number, body: string) => { readonly status?: number; readonly body: unknown } | undefined) {
    const requests = yield* Ref.make(Array.empty<{ readonly path: string; readonly authorization: string | undefined; readonly headers: IncomingHttpHeaders; readonly body: string }>());
    const abandonedPath = yield* Deferred.make<string>();
    const run = yield* FiberSet.makeRuntime<never>();
    const handle = Effect.fnUntraced(function* (request: IncomingMessage, response: ServerResponse) {
        const { url = '', headers } = request;
        const body = yield* Effect.promise(() => text(request));
        const earlier = yield* Ref.getAndUpdate(requests, Array.append({ path: url, authorization: headers.authorization, headers, body }));
        const reply = answer(url, earlier.filter(({ path }) => path === url).length, body);
        yield* reply === undefined ? Effect.promise((signal) => once(response, 'close', { signal })).pipe(Effect.andThen(Deferred.succeed(abandonedPath, url))) : Effect.sync(() => response.writeHead(reply.status ?? 200, { 'content-type': 'application/json' }).end(encodeBody(reply.body)));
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
    return { requests: Ref.get(requests), abandonedPath: Deferred.await(abandonedPath), url: new URL(`http://127.0.0.1:${port}`) };
});
const connect = (options: Parameters<typeof SchemaRegistry.layer>[0]) => Config.succeed(options).pipe(SchemaRegistry.layerConfig, Layer.provide(FetchHttpClient.layer), Layer.build, Effect.map(Context.get(SchemaRegistry)));

// --- [FIXTURES] ------------------------------------------------------------------------

const record = (...fields: readonly { readonly name: string; readonly type: string; readonly default?: string }[]) => new AvroSchemaFormat(Schema.Unknown, { definition: { type: 'record', name: 'Stock', fields: [...fields] } });
const initial = record({ name: 'sku', type: 'string' });
const extended = record({ name: 'sku', type: 'string' }, { name: 'warehouse', type: 'string', default: 'central' });
const breaking = record({ name: 'sku', type: 'string' }, { name: 'count', type: 'long' });

const rowOf = (columns: readonly Column[]) =>
    protoFile({ name: 'row.proto', messageType: [{ name: 'Row', field: columns.map(({ key, name, wide }) => ({ name, jsonName: name, number: key + 1, label: FieldDescriptorProto_Label.OPTIONAL, type: wide ? FieldDescriptorProto_Type.UINT32 : FieldDescriptorProto_Type.INT32 })) }] }).message('Row');
const lineages = [
    lineage(
        'Avro',
        (columns) => new AvroSchemaFormat(Schema.Unknown, { definition: { type: 'record', name: 'Row', fields: columns.map(({ name, earlier, wide }) => ({ name, aliases: [...earlier], type: wide ? 'double' : 'int', default: 0 })) } }),
        (_columns, values) => values,
    ),
    lineage(
        'Protobuf',
        (columns) => new ProtobufSchemaFormat(rowOf(columns)),
        (columns, values) => fromJson(rowOf(columns), values),
    ),
];
const subjects = MutableRef.make(0);

const payment = { card: '4111 1111 1111 1111' };
const cleartext = new JsonSchemaFormat(Payment);
const sealed = new JsonSchemaFormat(Schema.Struct({ card: Schema.String.annotate({ 'confluent:tags': ['PII'] }) }), {
    ruleSet: { domainRules: [{ name: 'card', kind: 'TRANSFORM', mode: RuleMode.WRITEREAD, type: 'ENCRYPT', tags: ['PII'], params: { 'encrypt.kek.name': 'payments', 'encrypt.kms.type': 'local-kms', 'encrypt.kms.key.id': 'payments-key' }, onFailure: 'ERROR,ERROR' }] },
});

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
const row = <A>(name: string, format: SchemaFormat<A>, { value, ...rowFields }: { readonly record: string; readonly value: A; readonly body: string }) => ({ name, format, ...rowFields, send: (topic: string, options?: Parameters<SchemaRegistry['Service']['codec']>[1]) => exchange(format, topic, value, options) });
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
            const registeredSchema = yield* SchemaRegistry.use(({ call }) => call(`framed-${name}-value`, (client, subject) => client.getLatestSchemaMetadata(subject)));
            assert.strictEqual(payload.toHex(), `00${(registeredSchema.id ?? 0).toString(16).padStart(8, '0')}${body}`);
            assert.deepStrictEqual(registeredSchema.metadata, metadata);
        }),
    );

    methods.effect.each(records)(
        'names the subject of a record strategy after the record $name states',
        Effect.fnUntraced(function* ({ name, record: recordName, send }) {
            yield* send(`named-${name}`, { subjectNameStrategyType: SubjectNameStrategyType.TOPIC_RECORD });
            assert.deepStrictEqual(yield* SchemaRegistry.use(({ call }) => call(`named-${name}-${recordName}`, (client, subject) => client.getAllVersions(subject))), [1]);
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
        'refuses a message that names its schema by the ID of the other kind, whatever its first bytes frame',
        Effect.fnUntraced(function* () {
            const { register, codec } = yield* SchemaRegistry;
            const { id } = yield* register('headed-value', initial);
            const { payload } = Result.getOrThrow(new ApicurioWireFormat().encode('headed', Uint8Array.fromHex('06772d39'), { id }));
            const { decode } = yield* codec(initial, { wireFormat: new ApicurioWireFormat(), subjectNameStrategyType: SubjectNameStrategyType.TOPIC });
            const failure = yield* Effect.flip(Effect.asVoid(decode('headed', payload, { 'apicurio.value.globalId': '7' })));
            assertInstanceOf(failure, SchemaRegistryError);
            assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Serialization' }, 'headed']);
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

layer(Registries.layer)('Registries', (server) => {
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

        lineages.forEach(({ name, formatFor, write, read }) => {
            methods.effect.prop(
                `reads each ${name} message in the columns of every later schema the registry calls compatible`,
                { steps: Arbitrary.array(Arbitrary.schema(Step), { maxLength: 8 }) },
                Effect.fnUntraced(function* ({ steps }) {
                    const { register, isCompatible, call } = yield* SchemaRegistry;
                    const topic = `${name}-${MutableRef.incrementAndGet(subjects)}`;
                    const subject = `${topic}-value`;
                    const first: readonly Column[] = [{ key: 0, name: 'f0', earlier: [], wide: false }];
                    yield* call(subject, (client) => client.updateConfig(subject, { compatibility: Compatibility.BACKWARD_TRANSITIVE }));
                    yield* register(subject, formatFor(first));
                    const { versions, log } = yield* Effect.reduce(
                        [...steps, Step.cases.Write.make({ writer: 0, seed: 7 })],
                        (): { readonly versions: Array.NonEmptyReadonlyArray<readonly Column[]>; readonly log: readonly { readonly version: number; readonly values: ReadonlyMap<number, number>; readonly payload: Uint8Array }[] } => ({ versions: [first], log: [] }),
                        (state, step) =>
                            Step.match(step, {
                                Evolve: Effect.fnUntraced(function* ({ field, change }) {
                                    const latest = Array.lastNonEmpty(state.versions);
                                    const next = changes[change](latest, field % latest.length, state.versions.length);
                                    return (yield* isCompatible(subject, formatFor(next))) ? yield* Effect.as(register(subject, formatFor(next)), { ...state, versions: Array.append(state.versions, next) }) : state;
                                }),
                                Write: Effect.fnUntraced(function* ({ writer, seed }) {
                                    const version = writer % state.versions.length;
                                    const columns = state.versions[version] ?? first;
                                    const values = new Map(columns.map(({ key }) => [key, (seed % 1000) + key + 1]));
                                    const payload = yield* write(columns, topic, Object.fromEntries(columns.map(({ key, name: field }) => [field, values.get(key) ?? 0])));
                                    return { ...state, log: [...state.log, { version, values, payload }] };
                                }),
                            }),
                    );
                    yield* Effect.forEach(versions, (columns, reader) =>
                        Effect.forEach(
                            log.filter(({ version }) => version <= reader),
                            Effect.fnUntraced(function* ({ values, payload }) {
                                assert.deepStrictEqual(
                                    yield* read(columns, topic, payload),
                                    columns.map(({ key, name: field }) => [field, values.get(key) ?? 0]),
                                );
                            }),
                        ),
                    );
                }),
                { arbitrary: { runs: 40, concurrency: 8 }, timeout: 120_000 },
            );
        });

        methods.effect(
            'sends an Avro record holding a type of another subject under its references, and reads it in a later schema',
            Effect.fnUntraced(function* () {
                const { register, codec, call } = yield* SchemaRegistry;
                const references = [{ name: 'shop.Money', subject: 'money-value', version: 1 }];
                const pricedFormat = <S extends Schema.Top>(message: S, ...added: readonly { readonly name: string; readonly type: string; readonly default: string }[]) =>
                    new AvroSchemaFormat(message, { references, definition: { type: 'record', name: 'Priced', namespace: 'shop', fields: [{ name: 'sku', type: 'string' }, { name: 'price', type: 'shop.Money' }, ...added] } });
                yield* register('money-value', new AvroSchemaFormat(Schema.Unknown, { definition: { type: 'record', name: 'Money', namespace: 'shop', fields: [{ name: 'cents', type: 'long' }] } }));
                const value = { sku: 'w-9', price: { cents: 250 } };
                const { payload } = yield* exchange(pricedFormat(Priced), 'priced', value);
                assert.deepStrictEqual((yield* call('priced-value', (client, subject) => client.getLatestSchemaMetadata(subject))).references, references);
                const laterCodec = yield* codec(pricedFormat(Schema.Struct({ ...Priced.fields, note: Schema.String }), { name: 'note', type: 'string', default: 'none' }));
                assert.deepStrictEqual(yield* laterCodec.decode('priced', payload), { ...value, note: 'none' });
            }),
        );

        methods.effect(
            'registers a Protobuf file by itself, then exchanges a message that imports it',
            Effect.fnUntraced(function* () {
                const { register } = yield* SchemaRegistry;
                const kind = protoFile({
                    name: 'kind.proto',
                    enumType: [
                        {
                            name: 'Kind',
                            value: [
                                { name: 'KIND_NONE', number: 0 },
                                { name: 'KIND_BOX', number: 1 },
                            ],
                        },
                    ],
                }).file;
                const parcel = protoFile({ name: 'parcel.proto', dependency: ['kind.proto'], messageType: [{ name: 'Parcel', field: [{ name: 'kind', jsonName: 'kind', number: 1, label: FieldDescriptorProto_Label.OPTIONAL, type: FieldDescriptorProto_Type.ENUM, typeName: '.audit.Kind' }] }] }, kind).message('Parcel');
                const format = new ProtobufSchemaFormat(parcel, { references: [{ name: 'kind.proto', subject: 'kind-value', version: 1 }] });
                assert.strictEqual((yield* Effect.flip(register('parcel-value', format))).reason._tag, 'InvalidSchema');
                yield* register('kind-value', { info: ProtobufSchemaFormat.info(kind) });
                yield* exchange(format, 'parcel', fromJson(parcel, { kind: 'KIND_BOX' }));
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
            const { redpanda } = yield* Registries;
            const requestCount = yield* Ref.make(0);
            const counted = HttpClient.HttpClient.pipe(Effect.map(HttpClient.tapRequest(() => Ref.update(requestCount, Number.increment))), Layer.effect(HttpClient.HttpClient), Layer.provide(FetchHttpClient.layer));
            const registry = yield* SchemaRegistry.make({ urls: [redpanda] }).pipe(Effect.provide(counted));
            const { encode, decode } = yield* registry.codec(avro, { autoRegisterSchemas: true });
            const send = Effect.flatMap(encode('counted', stock), ({ payload }) => decode('counted', payload));
            yield* send;
            const first = yield* Ref.get(requestCount);
            yield* Effect.replicateEffect(send, 50, { discard: true });
            assert.strictEqual(yield* Ref.get(requestCount), first);
        }),
    );

    server.effect.each([
        { name: 'registered', registryName: 'confluent' as const, options: { autoRegisterSchemas: true }, schema: sealed },
        { name: 'known', registryName: 'confluent' as const, options: {}, schema: sealed },
        { name: 'latest', registryName: 'confluent' as const, options: { useLatestVersion: true }, schema: sealed },
        { name: 'foreign', registryName: 'redpanda' as const, options: { useLatestVersion: true }, schema: cleartext },
    ])(
        'refuses to write under a $name schema $registryName holds without the rules of its format, and reads what was sent in clear',
        Effect.fnUntraced(function* ({ name, registryName, options, schema }) {
            const { [registryName]: url } = yield* Registries;
            const { register, codec } = yield* SchemaRegistry.make({ urls: [url], rules: encryption, retrySchedule: Schedule.recurs(0) }).pipe(Effect.provide(FetchHttpClient.layer));
            yield* register(`${name}-value`, schema);
            const { encode, decode } = yield* codec(sealed, { ...options, subjectNameStrategyType: SubjectNameStrategyType.TOPIC });
            const failure = yield* Effect.flip(encode(name, payment));
            assertInstanceOf(failure, SchemaRegistryError);
            assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Configuration' }, `${name}-value`]);
            const { payload } = yield* Effect.flatMap(codec(cleartext, { useLatestVersion: true, subjectNameStrategyType: SubjectNameStrategyType.TOPIC }), (theirs) => theirs.encode(name, payment));
            assert.deepStrictEqual(yield* decode(name, payload), payment);
        }),
    );
});

const cluster = { logicalCluster: 'lsrc-1', identityPoolIds: ['pool-1', 'pool-2'] };

it.live.each([
    { credentials: () => ({ _tag: 'Basic' as const, username: 'reader', password: secret }), authorizationHeader: 'Basic cmVhZGVyOnNlY3JldA==', grantRequest: undefined },
    { credentials: () => ({ _tag: 'Token' as const, token: secret }), authorizationHeader: 'Bearer secret', grantRequest: undefined },
    { credentials: (issuer: URL) => ({ _tag: 'OAuth' as const, issuer, clientId: 'app', clientSecret: secret, scope: 'schemas' }), authorizationHeader: 'Bearer granted', grantRequest: { path: '/token', authorization: 'Basic YXBwOnNlY3JldA==', body: 'grant_type=client_credentials&scope=schemas' } },
    { credentials: (issuer: URL) => ({ _tag: 'AzureManagedIdentity' as const, issuer, parameters: { resource: 'api://registry' } }), authorizationHeader: 'Bearer granted', grantRequest: { path: '/token?resource=api%3A%2F%2Fregistry', authorization: undefined, body: '' } },
])(
    'signs each request with the credentials behind $authorizationHeader, asking an issuer for its token once',
    Effect.fnUntraced(function* ({ credentials, authorizationHeader, grantRequest }) {
        const { requests, url } = yield* respond((path) => ({ body: path.startsWith('/token') ? { access_token: 'granted', expires_in: '3600' } : { id: 431 } }));
        const { register } = yield* connect({ urls: [url], cluster, credentials: credentials(new URL('/token', url)) });
        yield* Effect.all([register('river/ledger', initial, { normalize: true }), register('lake', initial)], { concurrency: 'unbounded' });
        const requestLog = (yield* requests).map(({ path, authorization, body, headers }) => ({ path, authorization, body, identityHeaders: [headers['target-sr-cluster'], headers['confluent-identity-pool-id']] }));
        assert.deepStrictEqual(
            requestLog.filter(({ path }) => path.startsWith('/token')),
            Array.fromNullishOr(grantRequest).map((grant) => ({ ...grant, identityHeaders: [undefined, undefined] })),
        );
        assert.sameDeepMembers(
            requestLog.filter(({ path }) => path.startsWith('/subjects')).map(({ body: _, ...rest }) => rest),
            ['/subjects/river%2Fledger/versions?normalize=true', '/subjects/lake/versions?normalize=false'].map((path) => ({ path, authorization: authorizationHeader, identityHeaders: ['lsrc-1', 'pool-1,pool-2'] })),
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
        const { requests, url } = yield* respond((path, requestCount) => ({ body: path === '/token' ? { access_token: `granted-${requestCount}`, expires_in: 100 } : { id: 1 } }));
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
        const { requests, url } = yield* respond((path, requestCount) => (requestCount === 0 ? { status: 503, body: {} } : { body: path === '/token' ? { access_token: 'granted' } : { id: 1 } }));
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
        const order = Schema.Struct({ card: Schema.String.annotate({ 'confluent:tags': ['PII'] }) });
        const params = { 'encrypt.kek.name': 'orders', 'encrypt.kms.type': 'local-kms', 'encrypt.kms.key.id': 'orders-key' };
        const format = new JsonSchemaFormat(order, { ruleSet: { domainRules: [{ name: 'card', kind: 'TRANSFORM', mode: RuleMode.WRITEREAD, type: 'ENCRYPT', tags: ['PII'], params }] } });
        const { requests, url } = yield* respond((path, requestCount, body) =>
            path.startsWith('/dek-registry') && requestCount === 0 && body === ''
                ? { status: 404, body: { error_code: 40_470, message: 'Key not found' } }
                : { body: { ...(path.startsWith('/schemas/ids') && format.info), id: 1, kekName: 'orders', ts: 0, ...(body.startsWith('{') && Schema.decodeSync(Schema.fromJsonString(Schema.JsonObject))(body)) } },
        );
        const { codec } = yield* connect({ urls: [url], credentials: { _tag: 'Token', token: secret }, rules: encryption });
        const { encode } = yield* codec(format, { autoRegisterSchemas: true, subjectNameStrategyType: SubjectNameStrategyType.TOPIC });
        const { payload } = yield* encode('orders', { card: '4111' });
        assert.notInclude(new TextDecoder().decode(payload), '4111');
        assert.deepStrictEqual(
            (yield* requests).map(({ path, authorization }) => [path.split('?')[0], authorization]),
            ['/subjects/orders-value/versions', '/schemas/ids/1', '/dek-registry/v1/keks/orders', '/dek-registry/v1/keks', '/dek-registry/v1/keks/orders/deks/orders-value/versions/1', '/dek-registry/v1/keks/orders/deks/orders-value'].map((path) => [path, 'Bearer secret']),
        );
    }),
);

it.live(
    'ends the request of a call that is interrupted',
    Effect.fnUntraced(function* () {
        const { abandonedPath, url } = yield* respond(() => undefined);
        const { register } = yield* connect({ urls: [url] });
        assertNone(yield* register('ledger', initial).pipe(Effect.timeoutOption('100 millis')));
        assert.strictEqual(yield* abandonedPath, '/subjects/ledger/versions?normalize=false');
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
