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

const NOW_MS = 1_750_000_000_000;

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
    { header: 'private', expected: false },
    { header: 'no-store', expected: false },
    { header: 'private="set-cookie"', expected: true },
])('cache control evaluates shared storage for $header as $expected', ({ header, expected }) => {
    assert.strictEqual(CacheControl.isShared(Schema.decodeSync(CacheControl)(header)), expected);
});

it.each(['max-age=-1', '===invalid==='])('cache control rejects malformed directive %s', (header) => {
    const decoded = Schema.decodeResult(CacheControl)(header);
    assertTrue(Result.isFailure(decoded));
    assert.strictEqual(decoded.failure._tag, 'SchemaError');
});

it.effect(
    'Problem.fromHttpSecurityError answers an unsigned request with 401 problem details, reported as ignored information',
    Effect.fnUntraced(function* () {
        const error = HttpSecurityError.of({ _tag: 'Unsigned' }, 'target');
        assert.deepStrictEqual([error[ErrorReporter.severity], error[ErrorReporter.ignore]], ['Info', true]);
        const web = HttpServerResponse.toWeb(Problem.fromHttpSecurityError(error));
        assert.include(web.headers.get('content-type') ?? '', 'application/problem+json');
        assert.deepStrictEqual([web.status, yield* Effect.promise(() => web.json())], [401, { type: 'about:blank', status: 401, title: 'Unauthorized' }]);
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
    'Content.bytes refuses a Stream body',
    Effect.fnUntraced(function* () {
        const refused = yield* Effect.flip(Content.bytes(HttpBody.stream(Stream.empty)));
        assert.strictEqual(refused._tag, 'IllegalArgumentError');
    }),
);

it.effect.each([
    { issued: -30, expires: 60 },
    { issued: 30, expires: 60 },
    { issued: 0, expires: -30 },
])(
    'rejectStale permits issued offset $issued and expires offset $expires seconds within tolerance',
    Effect.fnUntraced(function* ({ issued, expires }) {
        yield* TestClock.setTime(NOW_MS);
        yield* HttpSecurityError.rejectStale('sig', Duration.seconds(30), {
            issued: Option.some(DateTime.makeUnsafe(NOW_MS + issued * 1000)),
            expires: Option.some(DateTime.makeUnsafe(NOW_MS + expires * 1000)),
        });
    }),
);

it.effect.each([
    { issued: -31, expires: 60 },
    { issued: 31, expires: 60 },
    { issued: 0, expires: -31 },
])(
    'rejectStale refuses issued offset $issued and expires offset $expires seconds',
    Effect.fnUntraced(function* ({ issued, expires }) {
        yield* TestClock.setTime(NOW_MS);
        const failure = yield* Effect.flip(
            HttpSecurityError.rejectStale('sig', Duration.seconds(30), {
                issued: Option.some(DateTime.makeUnsafe(NOW_MS + issued * 1000)),
                expires: Option.some(DateTime.makeUnsafe(NOW_MS + expires * 1000)),
            }),
        );
        assert.deepStrictEqual(failure.reason, { _tag: 'Stale', skew: Duration.seconds(31) });
    }),
);
