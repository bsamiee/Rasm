import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { Duration, Effect, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

it('matches the media type by its essence, independently of parameters', () => {
    const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: Schema.Json });
    assert.strictEqual(endpoint.matchesContentType('application/json; charset=utf-8'), true);
    assert.strictEqual(endpoint.matchesContentType('text/plain'), false);
});

it.effect(
    'generates prefixed RFC 9562 UUIDv7 delivery ids and preserves the original endpoint when deriving settings',
    Effect.fnUntraced(function* () {
        const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: Schema.Json, idPrefix: 'evt_' });
        const derived = endpoint.with({ idPrefix: 'custom_', tolerance: Duration.minutes(10) });
        const version7 = Schema.is(Schema.String.check(Schema.isUUID(7)));
        const [originalId, derivedId] = yield* Effect.all([endpoint.generateId(), derived.generateId()]);
        assert.strictEqual(originalId.startsWith('evt_'), true);
        assert.strictEqual(version7(originalId.slice('evt_'.length)), true);
        assert.strictEqual(derivedId.startsWith('custom_'), true);
        assert.strictEqual(version7(derivedId.slice('custom_'.length)), true);
        assert.strictEqual(Duration.equals(endpoint.tolerance, Duration.minutes(5)), true);
        assert.strictEqual(Duration.equals(derived.tolerance, Duration.minutes(10)), true);
    }, Effect.provide(layer)),
);

it.each([
    { label: 'negative tolerance', invalid: { tolerance: Duration.millis(-1) } },
    { label: 'invalid media type', invalid: { contentType: 'application' } },
])('rejects Endpoint construction with $label', ({ invalid }) => {
    assert.throws(() => {
        Endpoint.make({ protocol: Scheme.standard, payload: Schema.Json, ...invalid });
    }, Schema.SchemaError);
});
