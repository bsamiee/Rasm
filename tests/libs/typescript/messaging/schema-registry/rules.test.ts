import { EncryptionExecutor, FieldEncryptionExecutor, getKmsDriver, JsonataExecutor, LocalKmsDriver, NoneAction } from '@confluentinc/schemaregistry';
import { assert, expect, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Rules } from '@rasm/schema-registry/rules';
import { Effect, ErrorReporter, Redacted } from 'effect';
import { TestClock } from 'effect/testing';
import { vi } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'rules scope registers local executors, actions, overrides and closes owned resources',
    Effect.fnUntraced(function* () {
        const executor = new JsonataExecutor();
        const action = new NoneAction();
        using executorClose = vi.spyOn(executor, 'close');
        using actionClose = vi.spyOn(action, 'close');
        const override = { type: executor.type(), onFailure: action.type(), disabled: true };
        const opened = yield* Effect.scoped(
            Effect.gen(function* () {
                const { registry, ruleConfig } = yield* Rules.make({ executors: [executor], actions: [action], overrides: [override], ruleConfig: { ordinary: 'visible', credential: Redacted.make('concealed') } });
                assert.strictEqual(registry.getExecutor(executor.type()), executor);
                assert.strictEqual(registry.getAction(action.type()), action);
                assert.deepStrictEqual(registry.getOverride(executor.type()), override);
                assert.deepStrictEqual(ruleConfig, { ordinary: 'visible', credential: 'concealed' });

                expect(executorClose).not.toHaveBeenCalled();
                expect(actionClose).not.toHaveBeenCalled();

                return registry;
            }),
        );

        expect(executorClose).toHaveBeenCalledOnce();
        expect(actionClose).toHaveBeenCalledOnce();

        assert.deepStrictEqual(opened.getExecutors(), []);
        assert.deepStrictEqual(opened.getActions(), []);
        assert.deepStrictEqual(opened.getOverrides(), []);
    }),
);

it.effect(
    'failed rule registration closes executors already registered in the open scope',
    Effect.fnUntraced(function* () {
        const registered = new JsonataExecutor();
        const rejected = new JsonataExecutor();
        const original = new TypeError('executor rejected setup');
        using closed = vi.spyOn(registered, 'close');
        using rejection = vi.spyOn(rejected, 'type').mockImplementation(() => {
            throw original;
        });
        const failure = yield* Rules.make({ executors: [registered, rejected] }).pipe(Effect.flip);
        assert.deepStrictEqual(failure.reason, { _tag: 'Configuration' });
        assert.strictEqual(failure.cause, original);

        expect(rejection).toHaveBeenCalledOnce();
        expect(closed).toHaveBeenCalledOnce();
    }),
);

it.effect(
    'a pre-registered KMS driver is reused instead of being registered again',
    Effect.fnUntraced(function* () {
        yield* Effect.scoped(Rules.make({ kms: [LocalKmsDriver] }));
        const existing = getKmsDriver(LocalKmsDriver.PREFIX);
        const register = vi.fn<typeof LocalKmsDriver.register>(LocalKmsDriver.register);
        yield* Effect.scoped(Rules.make({ kms: [{ PREFIX: LocalKmsDriver.PREFIX, register }] }));

        expect(register).not.toHaveBeenCalled();

        assert.strictEqual(getKmsDriver(LocalKmsDriver.PREFIX), existing);
    }),
);

it.effect(
    'KMS registration exceptions retain the driver subject and Configuration reason',
    Effect.fnUntraced(function* () {
        const original = new TypeError('driver rejected setup');
        const failure = yield* Rules.make({
            kms: [
                {
                    PREFIX: 'test-never-register://',
                    register: () => {
                        throw original;
                    },
                },
            ],
        }).pipe(Effect.flip);
        assert.deepStrictEqual(failure.reason, { _tag: 'Configuration' });
        assert.strictEqual(failure.subject, 'test-never-register://');
        assert.strictEqual(failure.cause, original);
        assert.strictEqual(failure[ErrorReporter.severity], 'Error');
    }),
);

it.effect(
    'both encryption executors read the live Effect test clock rather than a host timestamp or frozen startup time',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(1_700_000_000_000);
        const { registry } = yield* Rules.make({ encryption: [EncryptionExecutor, FieldEncryptionExecutor] });
        const encryption = registry.getExecutor('ENCRYPT_PAYLOAD');
        const fieldEncryption = registry.getExecutor('ENCRYPT');
        assertInstanceOf(encryption, EncryptionExecutor);
        assertInstanceOf(fieldEncryption, FieldEncryptionExecutor);
        assert.strictEqual(encryption.clock.now(), 1_700_000_000_000);
        assert.strictEqual(fieldEncryption.executor.clock.now(), 1_700_000_000_000);
        yield* TestClock.adjust('2 minutes');
        assert.strictEqual(encryption.clock.now(), 1_700_000_120_000);
        assert.strictEqual(fieldEncryption.executor.clock.now(), 1_700_000_120_000);
    }),
);
