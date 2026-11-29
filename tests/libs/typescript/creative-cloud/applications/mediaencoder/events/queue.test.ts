import { assert, it } from '@effect/vitest';
import { events } from '@rasm/mediaencoder/events/queue';
import { HostError } from '@rasm/object-model/host-object';
import { Deferred, Effect, Fiber, Option, Stream } from 'effect';
import { vi } from 'vitest';
import { EVENTS, hosted, JOB } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

vi.mock(import('adobe:uxp'), () => ({}));
vi.mock(import('adobe:fs'), () => ({}));

it.effect('names a completed job by the specifier of its group and batch item, its other fields the detail', () => {
    const host = hosted(true);
    return host.run(
        Effect.gen(function* () {
            const subscribed = vi.spyOn(host.queue, 'subscribeToEvent');
            const first = yield* events.pipe(Stream.runHead, Effect.forkScoped);
            yield* Deferred.await(host.completing);
            host.queue.dispatchEvent(Object.assign(new Event(EVENTS.complete), { jobId: 'j1', isOkToMoveFile: true }));
            assert.deepStrictEqual(yield* Fiber.join(first), Option.some({ name: EVENTS.complete, target: Option.some(JOB), detail: Option.some({ isOkToMoveFile: true }) }));
            assert.deepStrictEqual(subscribed.mock.calls, [[EVENTS.status], [EVENTS.next], [EVENTS.created], [EVENTS.complete]]);
        }),
    );
});

it.effect('fails with a refusal and adds no listener where subscribeToEvent answers false, as Media Encoder returns a refused subscription as a value', () => {
    const host = hosted(false);
    return host.run(
        Effect.gen(function* () {
            const failed = yield* events.pipe(Stream.runHead, Effect.flip);
            assert.instanceOf(failed, HostError);
            assert.strictEqual(failed.reason._tag, 'Refused');
            assert.deepStrictEqual(host.added.mock.calls, []);
        }),
    );
});
