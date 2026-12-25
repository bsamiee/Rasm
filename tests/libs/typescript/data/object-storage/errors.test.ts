import { assert, it } from '@effect/vitest';
import { ObjectStorageError } from '@rasm/object-storage/errors';
import { ErrorReporter, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const classify = ObjectStorageError.classify({ SoftMissing: 'NotFound' }, Schema.decodeUnknownSync(Schema.Struct({ status: Schema.optionalKey(Schema.Finite), code: Schema.optionalKey(Schema.String), headers: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)) })));

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { name: 'a code its provider names over its status', cause: { code: 'SoftMissing', status: 403 }, expected: { reason: 'NotFound' } },
    { name: 'the status of a code its provider leaves out', cause: { code: 'Unrecognized', status: 412 }, expected: { reason: 'PreconditionFailed' } },
    { name: 'neither code nor status', cause: {}, expected: { reason: 'Unavailable' } },
    { name: 'throttling with a delay in seconds', cause: { status: 429, headers: { 'retry-after': '120' } }, expected: { reason: 'Throttled', retryAfter: '120' } },
    { name: 'throttling until an HTTP date', cause: { status: 503, headers: { 'retry-after': 'Wed, 21 Oct 2026 07:28:00 GMT' } }, expected: { reason: 'Throttled', retryAfter: 'Wed, 21 Oct 2026 07:28:00 GMT' } },
    { name: 'throttling with a malformed delay', cause: { status: 429, headers: { 'retry-after': 'soon' } }, expected: { reason: 'Throttled' } },
    { name: 'a delay on an answer that is no throttling', cause: { status: 404, headers: { 'retry-after': '30' } }, expected: { reason: 'NotFound' } },
] as const)('reports $name as $expected, keeping its cause', ({ cause, expected }) => {
    const { cause: classifiedCause, ...reason } = classify(cause);
    const error = ObjectStorageError.of(reason, 'list', classifiedCause);
    assert.deepStrictEqual([error[ErrorReporter.attributes], error.cause], [{ subject: 'list', ...expected }, cause]);
});
