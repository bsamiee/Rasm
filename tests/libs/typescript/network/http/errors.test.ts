import { assert, it } from '@effect/vitest';
import { HttpSecurityError } from '@rasm/http/errors';
import { DateTime, Duration, Effect, Option } from 'effect';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NOW_MS = 1_750_000_000_000;

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { issued: -30, expires: 60 },
    { issued: 30, expires: 60 },
    { issued: 0, expires: -30 },
])(
    'rejectStale permits issued offset $issued and expires offset $expires seconds within tolerance',
    Effect.fnUntraced(function* ({ issued, expires }) {
        yield* TestClock.setTime(NOW_MS);
        yield* HttpSecurityError.rejectStale('sig', Duration.seconds(30), { issued: Option.some(DateTime.makeUnsafe(NOW_MS + issued * 1000)), expires: Option.some(DateTime.makeUnsafe(NOW_MS + expires * 1000)) });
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
        const failure = yield* Effect.flip(HttpSecurityError.rejectStale('sig', Duration.seconds(30), { issued: Option.some(DateTime.makeUnsafe(NOW_MS + issued * 1000)), expires: Option.some(DateTime.makeUnsafe(NOW_MS + expires * 1000)) }));
        assert.deepStrictEqual(failure.reason, { _tag: 'Stale', skew: Duration.seconds(31) });
    }),
);
