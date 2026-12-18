import { assert, it } from '@effect/vitest';
import { ObjectStorageError } from '@rasm/object-storage/errors';
import { ErrorReporter, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const classify = ObjectStorageError.classify({ SoftMissing: 'NotFound' }, Schema.decodeUnknownSync(Schema.Struct({ status: Schema.optionalKey(Schema.Finite), code: Schema.optionalKey(Schema.String), headers: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)) })));

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { cause: { status: 401 }, expected: 'AccessDenied' },
    { cause: { status: 403 }, expected: 'AccessDenied' },
    { cause: { status: 404 }, expected: 'NotFound' },
    { cause: { status: 412 }, expected: 'PreconditionFailed' },
    { cause: { status: 416 }, expected: 'RangeNotSatisfiable' },
    { cause: { status: 429 }, expected: 'Throttled' },
    { cause: { status: 503 }, expected: 'Throttled' },
    { cause: { status: 500 }, expected: 'Unavailable' },
    { cause: {}, expected: 'Unavailable' },
    { cause: { code: 'SoftMissing', status: 403 }, expected: 'NotFound' },
    { cause: { code: 'Unrecognized', status: 412 }, expected: 'PreconditionFailed' },
])('classifies $cause as $expected, keeping it as the cause', ({ cause, expected }) => {
    const error = classify('get', 'k')(cause);
    assert.strictEqual(error.reason._tag, expected);
    assert.strictEqual(error.cause, cause);
});

it('returns an error already classified as it is', () => {
    const classified = ObjectStorageError.of({ _tag: 'InvalidKey' }, 'put', 'first')();
    assert.strictEqual(classify('get', 'second')(classified), classified);
});

it.each([
    { name: 'a delay in seconds', status: 429, headers: { 'retry-after': '120' }, expected: { reason: 'Throttled', retryAfter: '120' } },
    { name: 'an HTTP date', status: 503, headers: { 'retry-after': 'Wed, 21 Oct 2026 07:28:00 GMT' }, expected: { reason: 'Throttled', retryAfter: 'Wed, 21 Oct 2026 07:28:00 GMT' } },
    { name: 'a malformed delay', status: 429, headers: { 'retry-after': 'soon' }, expected: { reason: 'Throttled' } },
    { name: 'no delay', status: 429, headers: {}, expected: { reason: 'Throttled' } },
    { name: 'a delay on an answer that is no throttling', status: 404, headers: { 'retry-after': '30' }, expected: { reason: 'NotFound' } },
] as const)('reports $name as $expected, without a key it was not given', ({ status, headers, expected }) => {
    assert.deepStrictEqual(classify('list')({ status, headers })[ErrorReporter.attributes], { operation: 'list', ...expected });
});
