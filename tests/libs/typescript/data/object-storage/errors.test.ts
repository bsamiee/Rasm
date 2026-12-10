import { assert, expect, it } from '@effect/vitest';
import { ObjectStorageError } from '@rasm/object-storage/errors';
import { DateTime, Duration, ErrorReporter, Option, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STATUS_CASES = [
    { status: 401, expected: 'AccessDenied' },
    { status: 403, expected: 'AccessDenied' },
    { status: 404, expected: 'NotFound' },
    { status: 412, expected: 'PreconditionFailed' },
    { status: 416, expected: 'RangeNotSatisfiable' },
    { status: 429, expected: 'Throttled' },
    { status: 503, expected: 'Throttled' },
    { status: 500, expected: 'Unavailable' },
    { status: undefined, expected: 'Unavailable' },
] as const;

const REPORTING_CASES = [
    { reason: { _tag: 'NotFound' as const }, severity: 'Info', ignore: true },
    { reason: { _tag: 'PreconditionFailed' as const }, severity: 'Info', ignore: true },
    { reason: { _tag: 'RangeNotSatisfiable' as const }, severity: 'Info', ignore: true },
    { reason: { _tag: 'InvalidKey' as const }, severity: 'Warn', ignore: false },
    { reason: { _tag: 'ExpiryOutOfRange' as const }, severity: 'Warn', ignore: false },
    { reason: { _tag: 'Unsupported' as const }, severity: 'Warn', ignore: false },
    { reason: { _tag: 'Throttled' as const, retryAfter: Option.none() }, severity: 'Warn', ignore: false },
    { reason: { _tag: 'AccessDenied' as const }, severity: 'Error', ignore: false },
    { reason: { _tag: 'Unavailable' as const }, severity: 'Error', ignore: false },
] as const;

// --- [MODELS] --------------------------------------------------------------------------

const ForeignError = Schema.Struct({
    status: Schema.optionalKey(Schema.Finite),
    code: Schema.optionalKey(Schema.String),
    retryAfter: Schema.optionalKey(Schema.String),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const readForeign = (cause: unknown) =>
    Option.match(Schema.decodeUnknownOption(ForeignError)(cause), {
        onNone: () => ({ status: 500 }),
        onSome: ({ status, code, retryAfter }) => ({
            status,
            code,
            headers: retryAfter === undefined ? undefined : { 'retry-after': retryAfter },
        }),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

it('formats messages with and without key and includes retryAfter when throttled', () => {
    const bare = ObjectStorageError.of({ _tag: 'Unavailable' }, 'list')();
    const keyed = ObjectStorageError.of({ _tag: 'NotFound' }, 'get', 'docs/plan.pdf')();
    const throttled = ObjectStorageError.of({ _tag: 'Throttled', retryAfter: Option.some({ _tag: 'Duration', duration: Duration.seconds(45) }) }, 'put', 'a.bin')();

    assert.strictEqual(bare.message, 'list unavailable');
    assert.strictEqual(keyed.message, 'get docs/plan.pdf not found');
    assert.strictEqual(throttled.message, 'put a.bin throttled retry after 45');
    assert.isUndefined(bare.cause);
});

it.each(STATUS_CASES)('classify maps HTTP status $status to $expected', ({ status, expected }) => {
    const classify = ObjectStorageError.classify({}, () => ({ status }));
    const error = classify('get', 'k')('boom');

    assert.strictEqual(error.reason._tag, expected);
});

it('preserves operation, key and foreign cause when classifying an error', () => {
    const cause = { status: 500 };
    const error = ObjectStorageError.classify({}, readForeign)('get', 'k')(cause);
    assert.strictEqual(error.operation, 'get');
    assert.deepStrictEqual(error.key, Option.some('k'));
    assert.strictEqual(error.cause, cause);
});

it('classify prefers custom code over HTTP status and passes through existing ObjectStorageError', () => {
    const classify = ObjectStorageError.classify({ CustomDenied: 'AccessDenied', SoftMissing: 'NotFound' }, readForeign);

    const existing = ObjectStorageError.of({ _tag: 'InvalidKey' }, 'put', '')();
    assert.strictEqual(classify('get', 'other')(existing), existing);

    assert.strictEqual(classify('head', 'k')({ code: 'CustomDenied', status: 500 }).reason._tag, 'AccessDenied');
    assert.strictEqual(classify('head', 'k')({ code: 'SoftMissing', status: 403 }).reason._tag, 'NotFound');
    assert.strictEqual(classify('head', 'k')({ code: 'Unrecognized', status: 412 }).reason._tag, 'PreconditionFailed');
});

it('classify parses numeric and HTTP-date Retry-After headers only for Throttled errors', () => {
    const classify = ObjectStorageError.classify({}, readForeign);

    const seconds = classify('put', 'k')({ status: 429, retryAfter: '120' });
    assert.deepStrictEqual(seconds.reason, { _tag: 'Throttled', retryAfter: Option.some({ _tag: 'Duration' as const, duration: Duration.seconds(120) }) });

    const dated = classify('put', 'k')({ status: 503, retryAfter: 'Wed, 21 Oct 2026 07:28:00 GMT' });
    assert.deepStrictEqual(dated.reason, {
        _tag: 'Throttled',
        retryAfter: Option.some({ _tag: 'DateTime' as const, dateTime: DateTime.makeUnsafe('2026-10-21T07:28:00.000Z') }),
    });

    const invalid = classify('put', 'k')({ status: 429, retryAfter: 'not-a-delay' });
    assert.deepStrictEqual(invalid.reason, { _tag: 'Throttled', retryAfter: Option.none() });
    assert.deepStrictEqual(classify('put', 'k')({ status: 429 }).reason, { _tag: 'Throttled', retryAfter: Option.none() });

    const nonThrottled = classify('get', 'k')({ status: 404, retryAfter: '30' });
    assert.strictEqual(nonThrottled.reason._tag, 'NotFound');
});

it.each(REPORTING_CASES)('reports $reason._tag as $severity (ignore=$ignore)', ({ reason, severity, ignore }) => {
    const error = ObjectStorageError.of(reason, 'get', 'file.bin')();
    assert.strictEqual(error[ErrorReporter.severity], severity);
    assert.strictEqual(error[ErrorReporter.ignore], ignore);
});

it('reports key when present, omits absent key, and includes formatted retryAfter in reporter attributes', () => {
    const keyed = ObjectStorageError.of({ _tag: 'NotFound' }, 'get', 'file.bin')();
    const bare = ObjectStorageError.of({ _tag: 'Throttled', retryAfter: Option.some({ _tag: 'Duration', duration: Duration.seconds(15) }) }, 'list')();

    expect(keyed[ErrorReporter.attributes]).toStrictEqual({ operation: 'get', reason: 'NotFound', key: 'file.bin' });
    expect(bare[ErrorReporter.attributes]).toStrictEqual({ operation: 'list', reason: 'Throttled', retryAfter: '15' });
});
