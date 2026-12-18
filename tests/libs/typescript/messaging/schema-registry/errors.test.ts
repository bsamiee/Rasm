import { RestError } from '@confluentinc/schemaregistry';
import { assert, it } from '@effect/vitest';
import { SchemaRegistryError } from '@rasm/schema-registry/errors';
import { Cause } from 'effect';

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
