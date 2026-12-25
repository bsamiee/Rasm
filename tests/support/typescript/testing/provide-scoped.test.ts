import { assert, expect, it } from '@effect/vitest';
import { Effect, Ref } from 'effect';
import { provideScoped } from '#/provide-scoped';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'stops what it started when the value cannot reach the test files',
    Effect.fnUntraced(function* () {
        const running = yield* Ref.make(false);
        const server = Effect.as(
            Effect.acquireRelease(Ref.set(running, true), () => Ref.set(running, false)),
            { url: () => 'http://localhost' },
        );

        const project = {
            provide: (_key: string, value: unknown) => {
                structuredClone(value);
            },
        };

        yield* Effect.promise(() => expect(provideScoped('server', server)(project)).rejects.toThrow(DOMException));
        assert.isFalse(yield* Ref.get(running));
    }),
);
