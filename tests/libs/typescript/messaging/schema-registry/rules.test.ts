import { CelExecutor, EncryptionExecutor, FieldEncryptionExecutor, getKmsDriver, LocalKmsDriver, type RuleExecutor, RuleMode } from '@confluentinc/schemaregistry';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { SchemaRegistryError } from '@rasm/schema-registry/errors';
import { JsonSchemaFormat } from '@rasm/schema-registry/formats/json';
import { SchemaRegistry } from '@rasm/schema-registry/registry';
import { Chunk, Duration, Effect, Layer, MutableRef, Redacted, Schema } from 'effect';
import { TestClock } from 'effect/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Order = Schema.Struct({ id: Schema.String, card: Schema.String.annotate({ 'confluent:tags': ['PII'] }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const passThrough = (type: string): RuleExecutor => ({ configure: () => undefined, type: () => type, transform: (_context, message) => Promise.resolve(message), close: () => undefined });

// --- [FIXTURES] ------------------------------------------------------------------------

const encrypted = new JsonSchemaFormat(Order, {
    ruleSet: { domainRules: [{ name: 'card', kind: 'TRANSFORM', mode: RuleMode.WRITEREAD, type: 'ENCRYPT', tags: ['PII'], params: { 'encrypt.kek.name': 'orders', 'encrypt.kms.type': 'local-kms', 'encrypt.kms.key.id': 'orders-key', 'encrypt.dek.expiry.days': '1' }, onFailure: 'ERROR,ERROR' }] },
});
const vault = SchemaRegistry.layerMemory({ rules: { encryption: [EncryptionExecutor, FieldEncryptionExecutor], kms: [LocalKmsDriver], config: { secret: Redacted.make('kept in the vault') } } });

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'encrypts a tagged field under a key of the vault, renewing it once the Effect clock passes its expiry',
    Effect.fnUntraced(function* () {
        const registry = yield* SchemaRegistry;
        const codec = yield* registry.codec(encrypted, { autoRegisterSchemas: true });
        const order = { id: 'a-1', card: '4111 1111 1111 1111' };
        const keyVersion = codec.encode('orders', order).pipe(
            Effect.tap(({ payload }) => Effect.map(codec.decode('orders', payload), (read) => assert.deepStrictEqual(read, order))),
            Effect.flatMap(({ payload }) => Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ card: Schema.Uint8ArrayFromBase64 })))(new TextDecoder().decode(payload.subarray(5)))),
            Effect.map(({ card }) => card.subarray(0, 5).toHex()),
        );
        assert.strictEqual(yield* keyVersion, '0000000001');
        yield* TestClock.setTime(Duration.toMillis('400 days'));
        assert.strictEqual(yield* keyVersion, '0000000002');
    }, Effect.provide(vault)),
);

it.effect(
    'refuses a message its condition rejects, before anything is sent',
    Effect.fnUntraced(
        function* () {
            const registry = yield* SchemaRegistry;
            const codec = yield* registry.codec(new JsonSchemaFormat(Order, { ruleSet: { domainRules: [{ name: 'numbered', kind: 'CONDITION', mode: RuleMode.WRITE, type: 'CEL', expr: 'message.id.startsWith("a-")' }] } }), { autoRegisterSchemas: true });
            yield* codec.encode('orders', { id: 'a-1', card: '' });
            const failure = yield* Effect.flip(codec.encode('orders', { id: 'b-1', card: '' }));
            assertInstanceOf(failure, SchemaRegistryError);
            assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Serialization' }, 'orders']);
        },
        Effect.provide(SchemaRegistry.layerMemory({ rules: { executors: [new CelExecutor()] } })),
    ),
);

it.effect(
    'refuses a codec whose schema asks for a rule nothing here runs, naming the rule',
    Effect.fnUntraced(function* () {
        const failure = yield* SchemaRegistry.use(({ codec }) => codec(encrypted)).pipe(Effect.provide(SchemaRegistry.layerMemory()), Effect.flip);
        assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Configuration' }, 'ENCRYPT']);
    }),
);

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
        const closed = MutableRef.make(Chunk.empty<string>());
        const close = (type: string) => () => {
            MutableRef.update(closed, Chunk.append(type));
        };
        const failing = {
            ...passThrough('FAILING'),
            close: () => {
                close('FAILING')();
                throw new Error('close failed');
            },
        };
        const rules = { executors: [failing, { ...passThrough('SURVIVING'), close: close('SURVIVING') }], actions: [{ configure: () => undefined, type: () => 'ACTION', run: () => Promise.resolve(), close: close('ACTION') }] };
        yield* Effect.sync(() => assert.isTrue(closed.pipe(MutableRef.get, Chunk.isEmpty))).pipe(Effect.provide(Layer.fresh(SchemaRegistry.layerMemory({ rules }))));
        assert.sameMembers(closed.pipe(MutableRef.get, Chunk.toArray), ['FAILING', 'SURVIVING', 'ACTION']);
    }),
);

it.effect(
    'closes the executors it registered before a later registration throws',
    Effect.fnUntraced(function* () {
        const closed = MutableRef.make(Chunk.empty<string>());
        const original = new TypeError('executor rejected setup');
        const registered = {
            ...passThrough('FIRST'),
            close: () => {
                MutableRef.update(closed, Chunk.append('FIRST'));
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
        assert.deepStrictEqual(closed.pipe(MutableRef.get, Chunk.toReadonlyArray), ['FIRST']);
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
