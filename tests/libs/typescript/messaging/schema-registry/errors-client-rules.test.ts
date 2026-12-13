import { EncryptionExecutor, FieldEncryptionExecutor, getKmsDriver, JsonataExecutor, LocalKmsDriver, NoneAction, RestError } from '@confluentinc/schemaregistry';
import { assert, expect, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { SchemaRegistry } from '@rasm/schema-registry/client';
import { SchemaRegistryError } from '@rasm/schema-registry/errors';
import { Rules } from '@rasm/schema-registry/rules';
import { Cause, Duration, Effect, ErrorReporter, Redacted } from 'effect';
import { FetchHttpClient, HttpClient } from 'effect/http';
import { TestClock } from 'effect/testing';
import { vi } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

it('a retryable REST status maps to Unavailable with its subject, cause, and status', () => {
    const original = new RestError('registry down', 503, 50_001);
    const failure = SchemaRegistryError.fromForeign('orders-value')(original);
    assert.strictEqual(failure.subject, 'orders-value');
    assert.strictEqual(failure.cause, original);
    assert.deepStrictEqual(failure.reason, { _tag: 'Unavailable', status: 503 });
});

it('a nonretryable server status preserves the registry error code', () => {
    const failure = SchemaRegistryError.fromForeign('orders-value')(new RestError('rejected', 501, 50_008));
    assert.deepStrictEqual(failure.reason, { _tag: 'Rejected', status: 501, errorCode: 50_008 });
});

it('a nested transport timeout maps to Unavailable without inventing a status', () => {
    const original = new TypeError('fetch failed', { cause: new Cause.TimeoutError() });
    const failure = SchemaRegistryError.fromForeign('orders-value')(original);
    assert.deepStrictEqual(failure.reason, { _tag: 'Unavailable' });
    assert.strictEqual(failure.cause, original);
});

it('a foreign nontransport exception maps to Serialization rather than a retryable fault', () => {
    const original = new RangeError('bad frame');
    const failure = SchemaRegistryError.fromForeign('orders-value')(original);
    assert.deepStrictEqual(failure.reason, { _tag: 'Serialization' });
    assert.strictEqual(failure.cause, original);
});

it.effect(
    'registry call classifies a missing schema from the real in-memory client',
    Effect.fnUntraced(function* () {
        const { call } = yield* SchemaRegistry.make({ baseURLs: ['mock://'] }).pipe(
            Effect.provideService(
                HttpClient.HttpClient,
                HttpClient.make(() => Effect.die('Mock registry made an HTTP request')),
            ),
        );
        const failure = yield* call('missing-value', (client) => client.getBySubjectAndId('missing-value', 123)).pipe(Effect.flip);
        assert.deepStrictEqual(failure.reason, { _tag: 'Rejected', status: 404, errorCode: 40_400 });
        assert.strictEqual(failure.subject, 'missing-value');
        assert.instanceOf(failure.cause, RestError);
    }),
);

it.live(
    'registry config and axios bridge transmit authenticated POST body and decode the supplied registry response via Effect HTTP',
    Effect.fnUntraced(function* () {
        const definition = { schema: '{"type":"string"}', schemaType: 'AVRO' };
        const fetcher = vi.fn<typeof fetch>(async (input, init) => {
            const request = new Request(input, init);
            assert.strictEqual(request.url, 'https://registry.invalid/subjects/river%2Fledger/versions?normalize=true');
            assert.strictEqual(request.method, 'POST');
            assert.strictEqual(request.headers.get('authorization'), 'Basic cmVhZGVyOnBhc3M=');
            assert.deepStrictEqual(await request.json(), definition);
            return Response.json({ id: 431 });
        });
        const { client, call } = yield* SchemaRegistry.make({
            baseURLs: ['https://registry.invalid'],
            basicAuthCredentials: { credentialsSource: 'USER_INFO', userInfo: Redacted.make('reader:pass') },
            cacheLatestTtl: Duration.seconds(13),
            retriesWait: Duration.millis(79),
            retriesMaxWait: Duration.millis(253),
            maxRetries: 0,
        }).pipe(Effect.provide(FetchHttpClient.layer), Effect.provideService(FetchHttpClient.Fetch, fetcher));
        assert.include(client.config(), { cacheLatestTtlSecs: 13, retriesWaitMs: 79, retriesMaxWaitMs: 253 });
        assert.strictEqual(yield* call('river/ledger', (opened) => opened.register('river/ledger', definition, true)), 431);

        expect(fetcher).toHaveBeenCalledOnce();
    }),
);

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
