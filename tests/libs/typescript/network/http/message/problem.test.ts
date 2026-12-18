import { assert, it } from '@effect/vitest';
import { HttpSecurityError } from '@rasm/http/errors';
import { Problem } from '@rasm/http/message/problem';
import { Array, Effect, ErrorReporter, Filter, Option, Ref, Schema } from 'effect';
import { HttpServerResponse } from 'effect/http';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'Problem.fromHttpSecurityError answers an unsigned request with 401 problem details',
    Effect.fnUntraced(function* () {
        const error = HttpSecurityError.of({ _tag: 'Unsigned' }, 'target');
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
        assert.deepStrictEqual(yield* Effect.promise(() => HttpServerResponse.toWeb(custom).json()), { type: 'about:blank', status: 429, title: 'Too Many Requests', detail: 'slow down' });
    }),
);
