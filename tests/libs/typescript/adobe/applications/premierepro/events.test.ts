import { assert, layer } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { events } from '@rasm/premierepro/events';
import { Effect, Fiber, Option, Stream } from 'effect';
import { vi } from 'vitest';
import { FakePremierePro, premiereProTestLayer } from '#/fake-premiere-pro';

// --- [TESTS] ---------------------------------------------------------------------------

layer(premiereProTestLayer, { buildPerTest: true })('events', (it) => {
    it.effect(
        'reports every project and sequence event by its name, a numeric one as text, then stops listening',
        Effect.fnUntraced(function* () {
            const { emitter } = yield* FakePremierePro;
            const names = ['projectOpened', 'projectActivated', 'projectClosed', '47', '53'];
            const reported = yield* events.pipe(Stream.take(names.length), Stream.runCollect, Effect.forkScoped);
            yield* emitter.ready;
            names.forEach((name) => {
                emitter.dispatchEvent(new Event(name));
            });
            assert.sameDeepMembers(
                yield* Fiber.join(reported),
                names.map((name) => ({ name, target: Option.none(), detail: Option.none() })),
            );
            assert.strictEqual(emitter.listenerCount(), 0);
        }),
    );

    it.effect(
        'removes the listeners already added when the application refuses another',
        Effect.fnUntraced(function* () {
            const { emitter, EventManager } = yield* FakePremierePro;
            const add = EventManager.addGlobalEventListener;
            const cause = new Error('closed host');
            const refuse = vi.fn<(name: string | number, listener: EventListener) => void>().mockThrow(cause);
            vi.spyOn(EventManager, 'addGlobalEventListener').mockImplementation((name, listener) => (name === 47 ? refuse : add)(name, listener));
            const failed = yield* events.pipe(Stream.runHead, Effect.flip);
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason._tag, failed.cause], ['Refused', cause]);
            assert.include(failed.subject, '47');
            assert.strictEqual(emitter.listenerCount(), 0);
        }),
    );
});
