import { assert, it } from '@effect/vitest';
import { PointerLock } from '@rasm/web-interaction/pointer/lock';
import { Effect, Option, Stream } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'reports a refusal by the name the browser gives it',
    Effect.fnUntraced(function* () {
        const absent = document.createElement('div');
        const refusal = yield* Effect.flip(Effect.tryPromise({ try: () => absent.requestPointerLock(), catch: (cause) => (cause instanceof DOMException ? cause.name : '') }));
        const answer = yield* Stream.runHead(PointerLock.stream(absent, { locked: true }));
        assert.match(refusal, /Error$/v);
        assert.deepStrictEqual(Option.getOrThrow(answer), PointerLock.Event.Refused({ name: refusal }));
    }),
);
