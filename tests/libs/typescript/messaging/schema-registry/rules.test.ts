import { EncryptionExecutor, FieldEncryptionExecutor, getKmsDriver, LocalKmsDriver, type RuleExecutor } from '@confluentinc/schemaregistry';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { JsonFormat } from '@rasm/schema-registry/formats/json';
import { Rules } from '@rasm/schema-registry/rules';
import { Chunk, Effect, Layer, MutableRef, Redacted, Schema } from 'effect';
import { TestClock } from 'effect/testing';
import { memoryRegistry } from '#/memory-registry';

// --- [FIXTURES] ------------------------------------------------------------------------

const passThrough = (type: string): RuleExecutor => ({ configure: () => undefined, type: () => type, transform: (_context, message) => Promise.resolve(message), close: () => undefined });

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'unwraps redacted rule configuration for the Confluent client',
    Effect.fnUntraced(function* () {
        const { ruleConfig } = yield* Rules.make({ ruleConfig: { ordinary: 'visible', credential: Redacted.make('concealed') } });
        assert.deepStrictEqual(ruleConfig, { ordinary: 'visible', credential: 'concealed' });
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
        const registry = yield* Effect.scoped(
            Rules.make({ executors: [failing, { ...passThrough('SURVIVING'), close: close('SURVIVING') }], actions: [{ configure: () => undefined, type: () => 'ACTION', run: () => Promise.resolve(), close: close('ACTION') }], overrides: [{ type: 'SURVIVING', onFailure: 'ACTION', disabled: true }] }).pipe(
                Effect.tap(() => Effect.sync(() => assert.isTrue(closed.pipe(MutableRef.get, Chunk.isEmpty)))),
                Effect.map((rules) => rules.registry),
            ),
        );
        assert.sameMembers(closed.pipe(MutableRef.get, Chunk.toArray), ['FAILING', 'SURVIVING', 'ACTION']);
        assert.deepStrictEqual([registry.getExecutors(), registry.getActions(), registry.getOverrides()], [[], [], []]);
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
        const failure = yield* Effect.flip(Rules.make({ executors: [registered, rejected] }));
        assert.deepStrictEqual([failure.reason, failure.cause], [{ _tag: 'Configuration' }, original]);
        assert.deepStrictEqual(closed.pipe(MutableRef.get, Chunk.toReadonlyArray), ['FIRST']);
    }),
);

it.effect(
    'configures executors with shared rule configuration under the options of each codec',
    Effect.fnUntraced(function* () {
        const configured = MutableRef.make<Readonly<Record<string, string>>>({});
        const executor: RuleExecutor = {
            ...passThrough('CUSTOM'),
            configure: (_client, config) => {
                MutableRef.set(configured, Object.fromEntries(config));
            },
        };
        const rules = Layer.effect(Rules, Rules.make({ executors: [executor], ruleConfig: { shared: Redacted.make('from-rules'), override: 'from-rules' } }));
        yield* JsonFormat.codec(Schema.Struct({ id: Schema.String }), { ruleConfig: { override: 'from-codec', local: 'only-codec' } }).pipe(Effect.provide(Layer.merge(memoryRegistry.layer, rules)));
        assert.deepStrictEqual(MutableRef.get(configured), { shared: 'from-rules', override: 'from-codec', local: 'only-codec' });
    }),
);

it.effect(
    'keeps a KMS driver that is already registered for its prefix',
    Effect.fnUntraced(function* () {
        yield* Effect.scoped(Rules.make({ kms: [LocalKmsDriver] }));
        const registered = getKmsDriver(LocalKmsDriver.PREFIX);
        yield* Effect.scoped(
            Rules.make({
                kms: [
                    {
                        PREFIX: LocalKmsDriver.PREFIX,
                        register: () => {
                            throw new Error('driver registered twice');
                        },
                    },
                ],
            }),
        );
        assert.strictEqual(getKmsDriver(LocalKmsDriver.PREFIX), registered);
    }),
);

it.effect(
    'names the KMS driver whose registration throws',
    Effect.fnUntraced(function* () {
        const original = new TypeError('driver rejected setup');
        const failure = yield* Rules.make({
            kms: [
                {
                    PREFIX: 'unregistered-kms://',
                    register: () => {
                        throw original;
                    },
                },
            ],
        }).pipe(Effect.flip);
        assert.deepStrictEqual([failure.reason, failure.subject, failure.cause], [{ _tag: 'Configuration' }, 'unregistered-kms://', original]);
    }),
);

it.effect(
    'runs both encryption executors on the Effect clock',
    Effect.fnUntraced(function* () {
        const { registry } = yield* Rules.make({ encryption: [EncryptionExecutor, FieldEncryptionExecutor] });
        const payload = registry.getExecutor('ENCRYPT_PAYLOAD');
        const field = registry.getExecutor('ENCRYPT');
        assertInstanceOf(payload, EncryptionExecutor);
        assertInstanceOf(field, FieldEncryptionExecutor);
        yield* TestClock.setTime(1_700_000_120_000);
        assert.deepStrictEqual([payload.clock.now(), field.executor.clock.now()], [1_700_000_120_000, 1_700_000_120_000]);
    }),
);
