import { RestError } from '@confluentinc/schemaregistry';
import { assert, it } from '@effect/vitest';
import { SchemaRegistryError } from '@rasm/schema-registry/errors';
import { Cause } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { label: 'a rate-limited request', cause: new RestError('rate limited', 429, 42_901), reason: { _tag: 'Unavailable', status: 429 } },
    { label: 'a registry that is down', cause: new RestError('registry down', 503, 50_003), reason: { _tag: 'Unavailable', status: 503 } },
    { label: 'a missing subject', cause: new RestError('missing', 404, 40_401), reason: { _tag: 'Rejected', status: 404, errorCode: 40_401 } },
    { label: 'a permanent server refusal', cause: new RestError('not implemented', 501, 50_101), reason: { _tag: 'Rejected', status: 501, errorCode: 50_101 } },
    { label: 'a transport timeout', cause: new TypeError('fetch failed', { cause: new Cause.TimeoutError() }), reason: { _tag: 'Unavailable' } },
    { label: 'an exception outside the transport', cause: new RangeError('bad frame'), reason: { _tag: 'Serialization' } },
] as const)('classifies $label as $reason', ({ cause, reason }) => {
    const failure = SchemaRegistryError.fromForeign('orders-value')(cause);
    assert.deepStrictEqual(failure.reason, reason);
    assert.deepStrictEqual([failure.subject, failure.cause], ['orders-value', cause]);
});
