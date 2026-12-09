import { assert, it } from '@effect/vitest';
import { events } from '@rasm/mediaencoder/events';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Deferred, Effect, Fiber, Option, Stream } from 'effect';
import { vi } from 'vitest';
import { Fixture } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

vi.mock(import('adobe:uxp'), () => ({}));
vi.mock(import('adobe:fs'), () => ({}));

it.effect('names a completed job by the specifier of its group and batch item, its other fields the detail', () => {
    const host = Fixture.hosted(true);
    return host.run(
        Effect.gen(function* () {
            const subscribed = vi.spyOn(host.queue, 'subscribeToEvent');
            const first = yield* events.pipe(Stream.runHead, Effect.forkScoped);
            yield* Deferred.await(host.completing);
            host.queue.dispatchEvent(Object.assign(new Event(Fixture.EVENTS.complete), { jobId: 'j1', isOkToMoveFile: true }));
            assert.deepStrictEqual(yield* Fiber.join(first), Option.some({ name: Fixture.EVENTS.complete, target: Option.some(Fixture.JOB), detail: Option.some({ isOkToMoveFile: true }) }));
            assert.deepStrictEqual(subscribed.mock.calls, [[Fixture.EVENTS.status], [Fixture.EVENTS.next], [Fixture.EVENTS.created], [Fixture.EVENTS.complete]]);
        }),
    );
});

it.effect('fails with a refusal and adds no listener where subscribeToEvent answers false', () => {
    const host = Fixture.hosted(false);
    return host.run(
        Effect.gen(function* () {
            const failed = yield* events.pipe(Stream.runHead, Effect.flip);
            assert.instanceOf(failed, ObjectModelError);
            assert.strictEqual(failed.reason._tag, 'Refused');
            assert.deepStrictEqual(host.added.mock.calls, []);
        }),
    );
});
