import { assert, it } from '@effect/vitest';
import { HttpSecurityError } from '@rasm/http/errors';
import { Problem } from '@rasm/http/message/problem';
import { Array, Cause, Effect, ErrorReporter, Filter, MutableRef, Option, Schema } from 'effect';
import { HttpServerResponse } from 'effect/http';

// --- [FIXTURES] ------------------------------------------------------------------------

const securityProblem = Filter.fromPredicateOption((error: Error) => Option.map(Option.liftPredicate(error, Schema.is(HttpSecurityError)), Problem.fromHttpSecurityError));

const reporting = () => {
    const reported = MutableRef.make<readonly Error[]>([]);
    return {
        reported,
        layer: ErrorReporter.layer([
            ErrorReporter.make(({ error }) => {
                MutableRef.update(reported, Array.append(error));
            }),
        ]),
    };
};

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'Problem.blank answers with RFC 9457 details named by the status',
    Effect.fnUntraced(function* () {
        const response = HttpServerResponse.toWeb(Problem.blank('TooManyRequests', { detail: 'slow down' }));
        assert.strictEqual(response.status, 429);
        assert.match(response.headers.get('content-type') ?? '', /^application\/problem\+json\b/v);
        assert.deepStrictEqual(yield* Effect.promise(() => response.json()), { type: 'about:blank', status: 429, title: 'Too Many Requests', detail: 'slow down' });
    }),
);

it.effect.each([
    { reason: { _tag: 'Origin', origin: 'https://evil.example' }, status: 403, reports: true },
    { reason: { _tag: 'Address', address: '127.0.0.1' }, status: 422, reports: true },
    { reason: { _tag: 'Unsigned' }, status: 401, reports: false },
] as const)(
    'Problem.respond answers $reason._tag with $status and reporting set to $reports',
    Effect.fnUntraced(function* ({ reason, status, reports }) {
        const { reported, layer } = reporting();
        const error = HttpSecurityError.of(reason, 'https://app.example');
        const response = yield* Effect.fail(error).pipe(Problem.respond(securityProblem), Effect.provide(layer));
        assert.strictEqual(response.status, status);
        assert.deepStrictEqual(MutableRef.get(reported), reports ? [error] : []);
    }),
);

it.effect(
    'Problem.respond passes an unmatched error on without reporting it',
    Effect.fnUntraced(function* () {
        const { reported, layer } = reporting();
        const error = new Cause.NoSuchElementError('unmatched');
        assert.strictEqual(yield* Effect.fail(error).pipe(Problem.respond(securityProblem), Effect.provide(layer), Effect.flip), error);
        assert.deepStrictEqual(MutableRef.get(reported), []);
    }),
);
