import { fromBinary, fromJson, toBinary } from '@bufbuild/protobuf';
import { FieldDescriptorProto_Label, FieldDescriptorProto_Type } from '@bufbuild/protobuf/wkt';
import { CelExecutor, EncryptionExecutor, FieldEncryptionExecutor, getKmsDriver, LocalKmsDriver, type Rule, type RuleAction, type RuleExecutor, RuleMode } from '@confluentinc/schemaregistry';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { SchemaRegistryError } from '@rasm/schema-registry/errors';
import type { SchemaFormat } from '@rasm/schema-registry/format';
import { AvroSchemaFormat } from '@rasm/schema-registry/formats/avro';
import { JsonSchemaFormat } from '@rasm/schema-registry/formats/json';
import { ProtobufSchemaFormat } from '@rasm/schema-registry/formats/protobuf';
import { SchemaRegistry } from '@rasm/schema-registry/registry';
import { ConfluentWireFormat } from '@rasm/schema-registry/wire-formats/confluent';
import { Array, Chunk, Duration, Effect, Layer, MutableRef, Predicate, Redacted, Schema } from 'effect';
import { TestClock } from 'effect/testing';
import { protoFile } from '#/proto-file';

// --- [TYPES] ---------------------------------------------------------------------------

const Newer = Schema.Struct({ sku: Schema.String, count: Schema.Int, number: Schema.String, warehouse: Schema.String });
const Older = Schema.Struct({ sku: Schema.String, count: Schema.Int, card: Schema.String });
const Order = Schema.Struct({ id: Schema.String, card: Schema.String.annotate({ 'confluent:tags': ['PII'] }) });
const Parcel = Schema.Struct({ card: Schema.String, seal: Schema.Uint8Array, marks: Schema.Array(Schema.Uint8Array), lines: Schema.Array(Schema.Struct({ card: Schema.String })) });

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [RULES]

const conditionRule: Rule = { name: 'kept', kind: 'CONDITION', mode: RuleMode.WRITE, type: 'CUSTOM', onFailure: 'DLQ' };
const ruleSet = { domainRules: [{ name: 'card', kind: 'TRANSFORM', mode: RuleMode.WRITEREAD, type: 'ENCRYPT', tags: ['PII'], params: { 'encrypt.kek.name': 'orders', 'encrypt.kms.type': 'local-kms', 'encrypt.kms.key.id': 'orders-key', 'encrypt.dek.expiry.days': '1' }, onFailure: 'ERROR,ERROR' }] };
const vault = SchemaRegistry.layerMemory({ rules: { encryption: [EncryptionExecutor, FieldEncryptionExecutor], kms: [LocalKmsDriver], config: { secret: Redacted.make('kept in the vault') } } });

const passThrough = (type: string): RuleExecutor => ({ configure: () => undefined, type: () => type, transform: (_context, message) => Promise.resolve(message), close: () => undefined });
const vaultRule = (ruleFields: Partial<Rule>): Rule => ({ name: 'sealed', kind: 'CONDITION', mode: RuleMode.WRITEREAD, type: 'VAULT', ...ruleFields });

// --- [FORMATS]

const encryptedFormat = new JsonSchemaFormat(Order, { ruleSet });

const text = { label: FieldDescriptorProto_Label.OPTIONAL, type: FieldDescriptorProto_Type.STRING };

const stockOf = (...names: readonly string[]) =>
    protoFile({
        name: 'stock.proto',
        messageType: [
            { name: 'Stock', field: [...names.map((name, index) => ({ ...text, name, jsonName: name, number: index + 1 })), { name: 'lines', jsonName: 'lines', number: 9, label: FieldDescriptorProto_Label.REPEATED, type: FieldDescriptorProto_Type.MESSAGE, typeName: '.audit.Line' }] },
            { name: 'Line', field: [{ ...text, name: 'card', jsonName: 'card', number: 1 }] },
        ],
    }).message('Stock');

const oldStock = stockOf('sku', 'card');
const newStock = stockOf('sku', 'number', 'warehouse');
const tags = { 'audit.Stock.card': ['PII'], 'audit.Stock.number': ['PII'], 'audit.Line.card': ['PII'] };

const taggedField = (...aliases: readonly string[]) => ({ type: 'string', 'confluent:tags': ['PII'], aliases });

const olderFormat = new AvroSchemaFormat(Older, {
    ruleSet,
    definition: {
        type: 'record',
        name: 'Stock',
        namespace: 'audit.first',
        fields: [
            { name: 'sku', type: 'string' },
            { name: 'count', type: 'int' },
            { name: 'card', ...taggedField() },
        ],
    },
});

const newerFormat = new AvroSchemaFormat(Newer, {
    definition: {
        type: 'record',
        name: 'Stock',
        namespace: 'audit.second',
        fields: [
            { name: 'number', ...taggedField('card') },
            { name: 'count', type: 'long' },
            { name: 'sku', type: 'string' },
            { name: 'warehouse', type: 'string', default: 'central' },
        ],
    },
});

const parcel = {
    type: 'record' as const,
    name: 'Parcel',
    fields: [
        { name: 'card', ...taggedField() },
        { name: 'seal', type: 'bytes' as const },
        { name: 'marks', type: { type: 'array' as const, items: { type: 'fixed' as const, name: 'Mark', size: 2 } } },
        { name: 'lines', type: { type: 'array' as const, items: { type: 'record' as const, name: 'Line', fields: [{ name: 'card', ...taggedField() }] } } },
    ],
};

// --- [CASES]

const evolutionCase = <A, B>(name: string, writer: SchemaFormat<A>, message: A, reader: SchemaFormat<B>, expected: B) => ({
    name,
    expected,
    decoding: Effect.gen(function* () {
        const { codec } = yield* SchemaRegistry;
        const { payload } = yield* Effect.flatMap(codec(writer, { autoRegisterSchemas: true }), ({ encode }) => encode('orders', message));
        return yield* Effect.flatMap(codec(reader), ({ decode }) => decode('orders', payload));
    }),
});

const freeze = <A>(value: A): A => {
    const parts = Predicate.isObjectOrArray(value) && !ArrayBuffer.isView(value) ? Object.values(value) : undefined;
    parts?.forEach((part) => {
        freeze(part);
    });
    return parts === undefined ? value : Object.freeze(value);
};

const forwardCase = <A extends B, B>(name: string, registeredFormat: SchemaFormat<A>, producer: SchemaFormat<B>, value: A) => ({
    name,
    value,
    forward: Effect.gen(function* () {
        const { register, codec } = yield* SchemaRegistry;
        yield* register('orders-value', registeredFormat);
        const { encode, decode } = yield* codec(producer, { useLatestVersion: true });
        const decodedValue = yield* Effect.flatMap(encode('orders', freeze(value)), ({ payload }) => decode('orders', payload));
        const { payload } = yield* encode('orders', freeze(decodedValue));
        return yield* Effect.flatMap(codec(registeredFormat), (consumer) => consumer.decode('orders', payload));
    }),
});

const outcome = (run: Effect.Effect<unknown, SchemaRegistryError | Schema.SchemaError>) =>
    run.pipe(
        Effect.as('passes'),
        Effect.catchTag('SchemaRegistryError', ({ reason, subject }) => Effect.succeed(`${reason._tag} ${subject}`)),
    );

// --- [TESTS] ---------------------------------------------------------------------------

// --- [ENCRYPTION]

it.effect(
    'encrypts a tagged field under a key of the vault, renewing it once the Effect clock passes its expiry',
    Effect.fnUntraced(function* () {
        const registry = yield* SchemaRegistry;
        const codec = yield* registry.codec(encryptedFormat, { autoRegisterSchemas: true });
        const order = { id: 'a-1', card: '4111 1111 1111 1111' };
        const keyVersion = codec.encode('orders', order).pipe(
            Effect.tap(({ payload }) => Effect.map(codec.decode('orders', payload), (decoded) => assert.deepStrictEqual(decoded, order))),
            Effect.flatMap(({ payload }) => Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ card: Schema.Uint8ArrayFromBase64 })))(new TextDecoder().decode(payload.subarray(5)))),
            Effect.map(({ card }) => card.subarray(0, 5).toHex()),
        );
        assert.strictEqual(yield* keyVersion, '0000000001');
        yield* TestClock.setTime(Duration.toMillis('400 days'));
        assert.strictEqual(yield* keyVersion, '0000000002');
    }, Effect.provide(vault)),
);

it.effect.each([
    forwardCase('Avro', new AvroSchemaFormat(Parcel, { ruleSet, definition: parcel }), new AvroSchemaFormat(Schema.Unknown, { definition: parcel }), { card: '4111', seal: Uint8Array.of(1, 2), marks: [Uint8Array.of(3, 4)], lines: [{ card: '42' }] }),
    forwardCase('JSON', encryptedFormat, new JsonSchemaFormat(Schema.Json), { id: 'a-1', card: '4111' }),
    forwardCase('Protobuf', new ProtobufSchemaFormat(oldStock, { ruleSet, metadata: { tags } }), new ProtobufSchemaFormat(oldStock), fromJson(oldStock, { sku: 'w-9', card: '4111', lines: [{ card: '42' }] })),
])(
    'encrypts a frozen $name message, and the one it received, without writing into either',
    Effect.fnUntraced(function* ({ forward, value }) {
        assert.deepStrictEqual(yield* forward, value);
    }, Effect.provide(vault)),
);

it.effect.each([
    evolutionCase('Avro message of an older schema', olderFormat, { sku: 'w-9', count: 3, card: '4111' }, newerFormat, { sku: 'w-9', count: 3, number: '4111', warehouse: 'central' }),
    evolutionCase('Protobuf message of an older schema', new ProtobufSchemaFormat(oldStock, { ruleSet, metadata: { tags } }), fromJson(oldStock, { sku: 'w-9', card: '4111' }), new ProtobufSchemaFormat(newStock), fromJson(newStock, { sku: 'w-9', number: '4111' })),
    evolutionCase(
        'Protobuf message of a newer schema',
        new ProtobufSchemaFormat(newStock, { ruleSet, metadata: { tags } }),
        fromJson(newStock, { sku: 'w-9', number: '4111', warehouse: 'south' }),
        new ProtobufSchemaFormat(oldStock),
        fromBinary(oldStock, toBinary(newStock, fromJson(newStock, { sku: 'w-9', number: '4111', warehouse: 'south' }))),
    ),
])(
    'reads an encrypted $name in the fields the consumer states',
    Effect.fnUntraced(function* ({ decoding, expected }) {
        assert.deepStrictEqual(yield* decoding, expected);
    }, Effect.provide(vault)),
);

it.effect(
    'decrypts by the rules a message was written under, once the latest schema states none',
    Effect.fnUntraced(function* () {
        const { register, codec } = yield* SchemaRegistry;
        const order = { id: 'a-1', card: '4111' };
        const { payload } = yield* Effect.flatMap(codec(encryptedFormat, { autoRegisterSchemas: true }), ({ encode }) => encode('orders', order));
        yield* register('orders-value', new JsonSchemaFormat(Order));
        const { decode } = yield* codec(encryptedFormat, { useLatestVersion: true });
        assert.deepStrictEqual(yield* decode('orders', payload), order);
    }, Effect.provide(vault)),
);

// --- [EXECUTION]

it.effect(
    'refuses a message its condition rejects, before anything is sent',
    Effect.fnUntraced(
        function* () {
            const registry = yield* SchemaRegistry;
            const codec = yield* registry.codec(new JsonSchemaFormat(Order, { ruleSet: { domainRules: [{ name: 'numbered', kind: 'CONDITION', mode: RuleMode.WRITE, type: 'CEL', expr: 'message.id.startsWith("a-")' }] } }), { autoRegisterSchemas: true });
            yield* codec.encode('orders', { id: 'a-1', card: '' });
            const failure = yield* Effect.flip(codec.encode('orders', { id: 'b-1', card: '' }));
            assertInstanceOf(failure, SchemaRegistryError);
            assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'ConditionFailed', rule: 'numbered' }, 'orders']);
        },
        Effect.provide(SchemaRegistry.layerMemory({ rules: { executors: [new CelExecutor()] } })),
    ),
);

it.effect(
    'runs the action a rule names for a message its condition rejects',
    Effect.fnUntraced(function* () {
        const letters = MutableRef.make(Chunk.empty<unknown>());
        const collect: RuleAction = {
            ...passThrough('DLQ'),
            run: ({ rule }, message) => {
                MutableRef.update(letters, Chunk.append([rule.name, message]));
                return Promise.resolve();
            },
        };
        const refusing = { ...passThrough('CUSTOM'), transform: () => Promise.resolve(false) };
        const { encode } = yield* SchemaRegistry.use(({ codec }) => codec(new JsonSchemaFormat(Order, { ruleSet: { domainRules: [conditionRule] } }), { autoRegisterSchemas: true })).pipe(Effect.provide(SchemaRegistry.layerMemory({ rules: { executors: [refusing], actions: [collect] } })));
        yield* encode('orders', { id: 'b-1', card: '' });
        assert.deepStrictEqual(letters.pipe(MutableRef.get, Chunk.toReadonlyArray), [['kept', { id: 'b-1', card: '' }]]);
    }),
);

it.effect(
    'tells a rule that could not run from one its message breaks, on both sides',
    Effect.fnUntraced(function* () {
        const outage = new Error('vault unreachable');
        const unreachable = (mode: RuleMode): RuleExecutor => ({ ...passThrough('VAULT'), transform: ({ ruleMode }, message) => (ruleMode === mode ? Promise.reject(outage) : Promise.resolve(message)) });
        const codec = (mode: RuleMode) =>
            SchemaRegistry.use((registry) => registry.codec(new JsonSchemaFormat(Order, { ruleSet: { domainRules: [{ name: 'sealed', kind: 'TRANSFORM', mode: RuleMode.WRITEREAD, type: 'VAULT' }] } }), { autoRegisterSchemas: true })).pipe(
                Effect.provide(SchemaRegistry.layerMemory({ rules: { executors: [unreachable(mode)] } })),
            );
        const order = { id: 'a-1', card: '' };
        const { decode, encode } = yield* codec(RuleMode.READ);
        const { payload } = yield* encode('orders', order);
        const failures = yield* Effect.all([Effect.flip(decode('orders', payload)), codec(RuleMode.WRITE).pipe(Effect.flatMap((failing) => Effect.flip(failing.encode('orders', order))))]);
        assert.deepStrictEqual(
            failures.filter(Schema.is(SchemaRegistryError)).map(({ reason, subject, cause }) => [reason, subject, cause]),
            Array.replicate([{ _tag: 'RuleFailed', rule: 'sealed' }, 'orders', outage], 2),
        );
    }),
);

it.effect.each([
    { label: 'that runs on writing', ruleSet: { domainRules: [vaultRule({ mode: RuleMode.WRITE })] }, outcomes: ['Configuration VAULT', 'passes'] },
    { label: 'that runs on reading', ruleSet: { domainRules: [vaultRule({ mode: RuleMode.READ })] }, outcomes: ['passes', 'Configuration VAULT'] },
    { label: 'over the encoded bytes', ruleSet: { encodingRules: [vaultRule({})] }, outcomes: ['Configuration VAULT', 'Configuration VAULT'] },
    { label: 'whose failure on writing passes', ruleSet: { domainRules: [vaultRule({ onFailure: 'NONE,ERROR' })] }, outcomes: ['passes', 'Configuration VAULT'] },
    { label: 'that runs between versions', ruleSet: { migrationRules: [vaultRule({ mode: RuleMode.UPGRADE })] }, outcomes: ['passes', 'passes'] },
    { label: 'that runs in the broker', ruleSet: { enableAt: 'SERVER', domainRules: [vaultRule({})] }, outcomes: ['passes', 'passes'] },
    { label: 'that is switched off', ruleSet: { domainRules: [vaultRule({ disabled: true })] }, outcomes: ['passes', 'passes'] },
    { label: 'that is overridden as switched off', ruleSet: { domainRules: [vaultRule({})] }, overrides: [{ type: 'VAULT', disabled: true }], outcomes: ['passes', 'passes'] },
    { label: 'whose failure names an action nothing here holds', ruleSet: { domainRules: [vaultRule({ type: 'REFUSING', onFailure: 'DLQ,NONE' })] }, outcomes: ['Configuration DLQ', 'passes'] },
])(
    'writes and reads under a rule $label with $outcomes',
    Effect.fnUntraced(function* ({ ruleSet: formatRules, overrides, outcomes }) {
        const { register, codec } = yield* SchemaRegistry.pipe(Effect.provide(SchemaRegistry.layerMemory({ rules: { overrides, executors: [{ ...passThrough('REFUSING'), transform: () => Promise.resolve(false) }] } })));
        const order = { id: 'a-1', card: '' };
        const format = new JsonSchemaFormat(Order, { ruleSet: formatRules });
        const { id } = yield* register('orders-value', format);
        const body = yield* Schema.encodeEffect(Schema.fromJsonString(Order))(order);
        const { payload } = yield* Effect.fromResult(new ConfluentWireFormat().encode('orders', new TextEncoder().encode(body), { id }));
        const { encode, decode } = yield* codec(format);
        assert.deepStrictEqual(yield* Effect.all([outcome(encode('orders', order)), outcome(decode('orders', payload))]), outcomes);
    }),
);

// --- [LIFECYCLE]

it.effect(
    'configures executors with the settings of the registry under those of each codec',
    Effect.fnUntraced(function* () {
        const configured = MutableRef.make<Readonly<Record<string, string>>>({});
        const executor: RuleExecutor = {
            ...passThrough('CUSTOM'),
            configure: (_client, config) => {
                MutableRef.set(configured, Object.fromEntries(config));
            },
        };
        yield* SchemaRegistry.use((registry) => registry.codec(new JsonSchemaFormat(Order), { ruleConfig: { override: Redacted.make('from-codec'), local: 'only-codec' } })).pipe(
            Effect.provide(SchemaRegistry.layerMemory({ rules: { executors: [executor], config: { shared: Redacted.make('from-registry'), override: 'from-registry' } } })),
        );
        assert.deepStrictEqual(MutableRef.get(configured), { shared: 'from-registry', override: 'from-codec', local: 'only-codec' });
    }),
);

it.effect(
    'closes every executor and action when its scope ends, even after one close throws',
    Effect.fnUntraced(function* () {
        const closeOrder = MutableRef.make(Chunk.empty<string>());
        const close = (type: string) => () => {
            MutableRef.update(closeOrder, Chunk.append(type));
        };
        const failing = {
            ...passThrough('FAILING'),
            close: () => {
                close('FAILING')();
                throw new Error('close failed');
            },
        };
        const rules = { executors: [failing, { ...passThrough('SURVIVING'), close: close('SURVIVING') }], actions: [{ configure: () => undefined, type: () => 'ACTION', run: () => Promise.resolve(), close: close('ACTION') }] };
        yield* Effect.sync(() => assert.isTrue(closeOrder.pipe(MutableRef.get, Chunk.isEmpty))).pipe(Effect.provide(Layer.fresh(SchemaRegistry.layerMemory({ rules }))));
        assert.sameMembers(closeOrder.pipe(MutableRef.get, Chunk.toArray), ['FAILING', 'SURVIVING', 'ACTION']);
    }),
);

it.effect(
    'closes the executors it registered before a later registration throws',
    Effect.fnUntraced(function* () {
        const closeOrder = MutableRef.make(Chunk.empty<string>());
        const original = new TypeError('executor rejected setup');
        const registered = {
            ...passThrough('FIRST'),
            close: () => {
                MutableRef.update(closeOrder, Chunk.append('FIRST'));
            },
        };
        const rejected = {
            ...passThrough('SECOND'),
            type: () => {
                throw original;
            },
        };
        const failure = yield* SchemaRegistry.layerMemory({ rules: { executors: [registered, rejected] } }).pipe(Layer.build, Effect.scoped, Effect.flip);
        assert.deepStrictEqual([failure.reason, failure.cause], [{ _tag: 'Configuration' }, original]);
        assert.deepStrictEqual(closeOrder.pipe(MutableRef.get, Chunk.toReadonlyArray), ['FIRST']);
    }),
);

it.effect(
    'keeps a KMS driver registered for its prefix, and names one whose registration throws',
    Effect.fnUntraced(function* () {
        const original = new TypeError('driver rejected setup');
        const refusing = (PREFIX: string) =>
            Layer.build(
                SchemaRegistry.layerMemory({
                    rules: {
                        kms: [
                            {
                                PREFIX,
                                register: () => {
                                    throw original;
                                },
                            },
                        ],
                    },
                }),
            ).pipe(Effect.scoped);
        LocalKmsDriver.register();
        const registered = getKmsDriver(LocalKmsDriver.PREFIX);
        yield* refusing(LocalKmsDriver.PREFIX);
        assert.strictEqual(getKmsDriver(LocalKmsDriver.PREFIX), registered);
        const failure = yield* Effect.flip(refusing('unregistered-kms://'));
        assert.deepStrictEqual([failure.reason, failure.subject, failure.cause], [{ _tag: 'Configuration' }, 'unregistered-kms://', original]);
    }),
);
