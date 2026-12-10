import { assert, it } from '@effect/vitest';
import { assertSuccess, assertTrue } from '@effect/vitest/utils';
import { HttpSecurityError } from '@rasm/http/errors';
import { CacheControl } from '@rasm/http/message/cache-control';
import { Content } from '@rasm/http/message/content';
import { Problem } from '@rasm/http/message/problem';
import { Array, DateTime, Duration, Effect, ErrorReporter, Filter, Option, Ref, Result, Schema, Stream } from 'effect';
import { HttpBody, HttpServerResponse } from 'effect/http';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SECURITY_STATUS_CASES = [
    { reason: { _tag: 'Protocol' as const, protocol: 'http:' }, status: 422, title: 'Unprocessable Content', severity: 'Warn', ignore: false },
    { reason: { _tag: 'Credentials' as const }, status: 422, title: 'Unprocessable Content', severity: 'Warn', ignore: false },
    { reason: { _tag: 'Port' as const, port: 0 }, status: 422, title: 'Unprocessable Content', severity: 'Warn', ignore: false },
    { reason: { _tag: 'Host' as const, host: 'localhost' }, status: 422, title: 'Unprocessable Content', severity: 'Warn', ignore: false },
    { reason: { _tag: 'Address' as const, address: '127.0.0.1' }, status: 422, title: 'Unprocessable Content', severity: 'Warn', ignore: false },
    { reason: { _tag: 'Redirect' as const, location: 'https://evil.example' }, status: 502, title: 'Bad Gateway', severity: 'Warn', ignore: false },
    { reason: { _tag: 'Unsigned' as const }, status: 401, title: 'Unauthorized', severity: 'Info', ignore: true },
    { reason: { _tag: 'Mismatch' as const }, status: 401, title: 'Unauthorized', severity: 'Info', ignore: true },
    { reason: { _tag: 'Stale' as const, skew: Duration.seconds(60) }, status: 401, title: 'Unauthorized', severity: 'Info', ignore: true },
    { reason: { _tag: 'Origin' as const, site: 'cross-site' }, status: 403, title: 'Forbidden', severity: 'Warn', ignore: false },
    { reason: { _tag: 'Authority' as const, authority: 'evil.example' }, status: 403, title: 'Forbidden', severity: 'Warn', ignore: false },
] as const;

const NOW_MS = 1_750_000_000_000;

const PROBLEM_BODY = Schema.Struct({ type: Schema.String, status: Schema.Finite, title: Schema.String });

// --- [COMPOSITION] ---------------------------------------------------------------------

it('decodes RFC 9111 directive arguments and case-insensitive names', () => {
    const decoded = Schema.decodeSync(CacheControl)('PUBLIC, Max-Age=3600, s-maxage=60, stale-while-revalidate=30, immutable, no-cache="set-cookie, authorization"');
    assert.deepStrictEqual(decoded, {
        public: true,
        'max-age': Duration.seconds(3600),
        's-maxage': Duration.seconds(60),
        'stale-while-revalidate': Duration.seconds(30),
        immutable: true,
        'no-cache': ['set-cookie', 'authorization'],
    });
});

it('encodes qualified directives and delta seconds', () => {
    assert.strictEqual(Schema.encodeSync(CacheControl)(CacheControl.noStore), 'private, no-store');
    assert.strictEqual(Schema.encodeSync(CacheControl)({ 'max-age': Duration.zero, 'stale-if-error': Duration.seconds(90), 'no-cache': ['etag', 'content-type'] }), 'max-age=0, stale-if-error=90, no-cache="etag, content-type"');
    assertSuccess(Schema.decodeResult(CacheControl)('max-age=0, stale-if-error=90'), { 'max-age': Duration.zero, 'stale-if-error': Duration.seconds(90) });
});

it.each([
    { header: 'public, max-age=3600', expected: true },
    { header: 'private, no-store', expected: false },
    { header: 'private', expected: false },
    { header: 'no-store', expected: false },
    { header: 'private="set-cookie"', expected: true },
    { header: 'no-cache', expected: true },
    { header: '', expected: true },
])('cache control evaluates shared storage for $header as $expected', ({ header, expected }) => {
    assert.strictEqual(CacheControl.isShared(Schema.decodeSync(CacheControl)(header)), expected);
});

it.each(['max-age="not-a-number"', 'max-age=-1', 'max-age=1.5', '===invalid==='])('cache control rejects malformed directive %s', (header) => {
    const decoded = Schema.decodeResult(CacheControl)(header);
    assertTrue(Result.isFailure(decoded));
    assert.strictEqual(decoded.failure._tag, 'SchemaError');
});

it.effect.each(SECURITY_STATUS_CASES)(
    'Problem.fromHttpSecurityError maps $reason._tag to HTTP $status with severity $severity',
    Effect.fnUntraced(function* ({ reason, status, title, severity, ignore }) {
        const error = HttpSecurityError.of(reason, 'target');
        assert.strictEqual(error[ErrorReporter.severity], severity);
        assert.strictEqual(error[ErrorReporter.ignore], ignore);

        const response = Problem.fromHttpSecurityError(error);
        assert.strictEqual(response.status, status);
        const web = HttpServerResponse.toWeb(response);
        assert.include(web.headers.get('content-type') ?? '', 'application/problem+json');
        const body = yield* Effect.promise(() => web.json()).pipe(Effect.flatMap(Schema.decodeUnknownEffect(PROBLEM_BODY)));
        assert.deepStrictEqual(body, { type: 'about:blank', status, title });
    }),
);

it.effect(
    'Problem.respond maps matched errors, reports to ErrorReporter, and lets unmatched errors propagate',
    Effect.fnUntraced(function* () {
        const reported = yield* Ref.make<readonly Error[]>([]);
        const runSync = Effect.runSyncWith(yield* Effect.context<never>())<void, never>;
        const reporter = ErrorReporter.make(({ error }) => {
            reported.pipe(Ref.update(Array.append(error)), runSync);
        });
        const mapSecurity = Filter.fromPredicateOption<HttpSecurityError | string, HttpServerResponse.HttpServerResponse>((error) => (Schema.is(HttpSecurityError)(error) ? Option.some(Problem.fromHttpSecurityError(error)) : Option.none()));

        const origin = HttpSecurityError.of({ _tag: 'Origin' }, 'https://app.example');
        const handled = yield* Effect.fail(origin).pipe(Problem.respond(mapSecurity), Effect.provide(ErrorReporter.layer([reporter])));
        assert.strictEqual(handled.status, 403);
        assert.deepStrictEqual(yield* Ref.get(reported), [origin]);

        const unmatched = yield* Effect.fail('other-error').pipe(Problem.respond(mapSecurity), Effect.provide(ErrorReporter.layer([reporter])), Effect.flip);
        assert.strictEqual(unmatched, 'other-error');
        assert.deepStrictEqual(yield* Ref.get(reported), [origin]);

        const custom = Problem.blank('TooManyRequests', { detail: 'slow down' });
        assert.strictEqual(custom.status, 429);
        assert.deepStrictEqual(yield* Effect.promise(() => HttpServerResponse.toWeb(custom).json()), {
            type: 'about:blank',
            status: 429,
            title: 'Too Many Requests',
            detail: 'slow down',
        });
    }),
);

it.effect(
    'Content.bytes extracts Uint8Array and Empty bodies and refuses Stream bodies',
    Effect.fnUntraced(function* () {
        const raw = new Uint8Array([1, 2, 3]);
        assert.deepStrictEqual(yield* Content.bytes(HttpBody.uint8Array(raw)), new Uint8Array([1, 2, 3]));
        assert.deepStrictEqual(yield* Content.bytes(HttpBody.empty), new Uint8Array());

        const streamError = yield* Effect.flip(Content.bytes(HttpBody.stream(Stream.make(raw))));
        assert.strictEqual(streamError._tag, 'IllegalArgumentError');
    }),
);

it.effect.each([
    { issued: -30, expires: 60 },
    { issued: 30, expires: 60 },
    { issued: 0, expires: -30 },
    { issued: undefined, expires: 0 },
])(
    'rejectStale permits issued offset $issued and expires offset $expires seconds within tolerance',
    Effect.fnUntraced(function* ({ issued, expires }) {
        yield* TestClock.setTime(NOW_MS);
        yield* HttpSecurityError.rejectStale('sig', Duration.seconds(30), {
            issued: Option.map(Option.fromUndefinedOr(issued), (seconds) => DateTime.makeUnsafe(NOW_MS + seconds * 1000)),
            expires: Option.some(DateTime.makeUnsafe(NOW_MS + expires * 1000)),
        });
    }),
);

it.effect.each([
    { issued: -31, expires: 60, skew: 31 },
    { issued: 31, expires: 60, skew: 31 },
    { issued: 0, expires: -31, skew: 31 },
    { issued: undefined, expires: -31, skew: 31 },
])(
    'rejectStale refuses issued offset $issued and expires offset $expires seconds with skew $skew',
    Effect.fnUntraced(function* ({ issued, expires, skew }) {
        yield* TestClock.setTime(NOW_MS);
        const failure = yield* Effect.flip(
            HttpSecurityError.rejectStale('sig', Duration.seconds(30), {
                issued: Option.map(Option.fromUndefinedOr(issued), (seconds) => DateTime.makeUnsafe(NOW_MS + seconds * 1000)),
                expires: Option.some(DateTime.makeUnsafe(NOW_MS + expires * 1000)),
            }),
        );
        assert.deepStrictEqual(failure.reason, { _tag: 'Stale', skew: Duration.seconds(skew) });
    }),
);
