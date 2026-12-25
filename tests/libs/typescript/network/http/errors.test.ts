import { assert, it } from '@effect/vitest';
import { HttpSecurityError } from '@rasm/http/errors';
import { Array, DateTime, Duration, Effect, ErrorReporter, Function, MutableRef, Option } from 'effect';
import { HttpEffect } from 'effect/http';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { issued: Option.some(-30), expires: Option.some(60), reason: undefined },
    { issued: Option.some(30), expires: Option.some(60), reason: undefined },
    { issued: Option.some(0), expires: Option.some(-30), reason: undefined },
    { issued: Option.none(), expires: Option.none(), reason: undefined },
    { issued: Option.some(-31), expires: Option.some(60), reason: { _tag: 'Stale', skew: Duration.seconds(31) } },
    { issued: Option.some(31), expires: Option.some(60), reason: { _tag: 'Stale', skew: Duration.seconds(31) } },
    { issued: Option.some(0), expires: Option.some(-31), reason: { _tag: 'Stale', skew: Duration.seconds(31) } },
    { issued: Option.none(), expires: Option.some(-31), reason: { _tag: 'Stale', skew: Duration.seconds(31) } },
] as const)(
    'rejectStale allows 30 seconds of skew for issued $issued and expires $expires seconds from now and answers $reason',
    Effect.fnUntraced(function* ({ issued, expires, reason }) {
        const rejected = yield* HttpSecurityError.rejectStale('signature', Duration.seconds(30), { issued: Option.map(issued, DateTime.fromEpochSeconds), expires: Option.map(expires, DateTime.fromEpochSeconds) }).pipe(Effect.match({ onFailure: (error) => error.reason, onSuccess: Function.constUndefined }));
        assert.deepStrictEqual(rejected, reason);
    }),
);

it.effect.each([
    { reason: { _tag: 'Origin', origin: 'https://evil.example' }, answer: { type: 'about:blank', status: 403, title: 'Forbidden' }, reports: true },
    { reason: { _tag: 'Unsigned' }, answer: { type: 'about:blank', status: 401, title: 'Unauthorized' }, reports: false },
] as const)(
    'a server answers a request refused as $reason._tag with a problem and reporting set to $reports',
    Effect.fnUntraced(function* ({ reason, answer, reports }) {
        const reported = MutableRef.make<readonly Error[]>([]);
        const reporter = ErrorReporter.make(({ error }) => {
            MutableRef.update(reported, Array.append(error));
        });
        const refused = HttpSecurityError.of(reason, 'https://app.example');
        const services = yield* Effect.context<never>().pipe(Effect.provide(ErrorReporter.layer([reporter])));
        const handle = refused.pipe(Effect.fail, HttpEffect.toWebHandlerWith(services));
        const response = yield* Effect.promise(() => handle(new Request('https://app.example/')));
        assert.deepStrictEqual([response.status, yield* Effect.promise(() => response.json())], [answer.status, answer]);
        assert.deepStrictEqual(MutableRef.get(reported), reports ? [refused] : []);
    }),
);
