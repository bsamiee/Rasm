import { assert, it } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { events } from '@rasm/premierepro/events';
import { Array, Effect, Fiber, Option, Stream } from 'effect';
import { Fixture } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NAMES = ['projectOpened', 'projectActivated', 'projectClosed', 'sequenceActivated', 'sequenceClosed'] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each(NAMES)('registers, emits, and removes listeners for %s', (name) => {
    const host = Fixture.hosted(true);
    return host.run(
        Effect.gen(function* () {
            const first = yield* events.pipe(Stream.runHead, Effect.forkScoped);
            yield* host.ready;
            assert.sameMembers(
                Array.map(host.listeners.addGlobalEventListener.mock.calls, ([registered]) => registered),
                [...NAMES],
            );
            host.emitter.dispatchEvent(Object.assign(new Event(name), { guid: 'not a target reference', status: 7 }));
            assert.deepStrictEqual(yield* Fiber.join(first), Option.some({ name, target: Option.none(), detail: Option.none() }));
            assert.sameDeepMembers(host.listeners.removeGlobalEventListener.mock.calls, host.listeners.addGlobalEventListener.mock.calls);
            assert.strictEqual(host.emitter.listenerCount(), 0);
        }),
    );
});

it.effect('stringifies a numeric host event name without changing its registration value', () => {
    const host = Fixture.hosted(true, { constants: { ProjectEvent: { OPENED: 13, ACTIVATED: 29, CLOSED: 31 }, SequenceEvent: { ACTIVATED: 47, CLOSED: 53 } } });
    return host.run(
        Effect.gen(function* () {
            const first = yield* events.pipe(Stream.runHead, Effect.forkScoped);
            yield* host.ready;
            assert.sameMembers(
                Array.map(host.listeners.addGlobalEventListener.mock.calls, ([registered]) => registered),
                [13, 29, 31, 47, 53],
            );
            host.emitter.dispatchEvent(new Event('47'));
            assert.deepStrictEqual(yield* Fiber.join(first), Option.some({ name: '47', target: Option.none(), detail: Option.none() }));
        }),
    );
});

it.effect('refuses a throwing global listener registration and removes all listeners already registered', () => {
    const cause = new Error('closed host');
    const host = Fixture.hosted(true, {
        beforeListen: (name) => {
            Option.liftPredicate(name, (entry) => entry !== 'sequenceActivated').pipe(Option.getOrThrowWith(() => cause));
        },
    });
    return host.run(
        Effect.gen(function* () {
            const failed = yield* events.pipe(Stream.runHead, Effect.flip);
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject, failed.cause], ['Refused', 'global listener of sequenceActivated', cause]);
            assert.include(
                Array.map(host.listeners.addGlobalEventListener.mock.calls, ([name]) => name),
                'sequenceActivated',
            );
            assert.strictEqual(host.emitter.listenerCount(), 0);
        }),
    );
});
