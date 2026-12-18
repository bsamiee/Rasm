import { assert, layer } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { events } from '@rasm/premierepro/events';
import { Effect, Fiber, Stream, Struct } from 'effect';
import { vi } from 'vitest';
import { FakePremierePro, premiereProTestLayer } from '#/fake-premiere-pro';

// --- [COMPOSITION] ---------------------------------------------------------------------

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
            assert.sameMembers((yield* Fiber.join(reported)).map(Struct.get('name')), names);
            assert.strictEqual(emitter.listenerCount(), 0);
        }),
    );

    it.effect(
        'removes the listeners already added when the application refuses another',
        Effect.fnUntraced(function* () {
            const { emitter, EventManager, Constants } = yield* FakePremierePro;
            const add = EventManager.addGlobalEventListener;
            const cause = new Error('closed host');
            const refuse = vi.fn<typeof add>().mockThrow(cause);
            vi.spyOn(EventManager, 'addGlobalEventListener').mockImplementation((name, listener) => (name === Constants.SequenceEvent.ACTIVATED ? refuse : add)(name, listener));
            const failed = yield* events.pipe(Stream.runHead, Effect.flip);
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason._tag, failed.cause], ['Refused', cause]);
            assert.strictEqual(emitter.listenerCount(), 0);
        }),
    );
});
