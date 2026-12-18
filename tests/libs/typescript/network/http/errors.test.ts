import { assert, it } from '@effect/vitest';
import { HttpSecurityError } from '@rasm/http/errors';
import { DateTime, Duration, Effect, Function, Option } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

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
