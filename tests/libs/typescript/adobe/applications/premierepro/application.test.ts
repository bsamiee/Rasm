import { assert } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { PremierePro } from '@rasm/premierepro/application';
import { SearchError } from '@rasm/search/errors';
import { Effect, Fiber, Option, Stream } from 'effect';
import { vi } from 'vitest';
import { FakePremierePro } from '#/fake-premiere-pro';

// --- [FIXTURES] ------------------------------------------------------------------------

const WRITTEN = { name: 'rendered.png', nativePath: '/plugin-temp/rendered.png' };

// --- [TESTS] ---------------------------------------------------------------------------

FakePremierePro.suite('PremierePro', (suite) => {
    suite.effect('answers a script returning a sequence with its guid', () => Effect.map(PremierePro.execute("(function () { return resolve('/project/sequence[1]'); })"), (answer) => assertSome(answer, { type: 'Sequence', specifier: '/project/sequence[@guid="b2"]', valid: true, name: 'Final' })));

    suite.effect(
        'finds no project and no sequences while none is open',
        Effect.fnUntraced(function* () {
            const { Project } = yield* FakePremierePro;
            vi.spyOn(Project, 'getActiveProject').mockResolvedValue(null);
            const { sequences, containment } = yield* PremierePro.snapshot;
            assert.isEmpty(sequences);
            const failed = yield* Effect.flip(containment.resolve(yield* Specifier.parse('/project')));
            assert.deepStrictEqual([failed.reason._tag, failed.subject], ['Missing', 'project']);
        }),
    );

    // --- [RENDERS]

    suite.effect(
        'exports the frame at the player position, in the size of its sequence, to the written file',
        Effect.fnUntraced(function* () {
            const {
                Exporter,
                sequences: [, final],
            } = yield* FakePremierePro;
            yield* PremierePro.render(yield* Specifier.parse('/project/sequence[@guid="b2"]'), WRITTEN);
            assert.deepStrictEqual(Exporter.exportSequenceFrame.mock.calls, [[final, { seconds: 5 }, 'rendered.png', '/plugin-temp/', 1080, 1920]]);
        }),
    );

    suite.effect(
        'refuses a project, which has no frame',
        Effect.fnUntraced(function* () {
            const { Exporter } = yield* FakePremierePro;
            const failed = yield* Effect.flip(PremierePro.render(yield* Specifier.parse('/project'), WRITTEN));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject, Exporter.exportSequenceFrame.mock.calls], ['Missing', 'sequence', []]);
        }),
    );

    suite.effect(
        'fails when the application answers that it exported nothing',
        Effect.fnUntraced(function* () {
            const { Exporter } = yield* FakePremierePro;
            Exporter.exportSequenceFrame.mockResolvedValue(false);
            const failed = yield* Effect.flip(PremierePro.render(yield* Specifier.parse('/project/sequence[0]'), WRITTEN));
            assert.instanceOf(failed, ObjectModelError);
            assert.strictEqual(failed.reason._tag, 'Refused');
        }),
    );

    // --- [EVENTS]

    suite.effect(
        'reports every project and sequence event by its name, a numeric one as text, then stops listening',
        Effect.fnUntraced(function* () {
            const { emitter } = yield* FakePremierePro;
            const names = ['projectOpened', 'projectActivated', 'projectClosed', '47', '53'];
            const reported = yield* PremierePro.events.pipe(Stream.take(names.length), Stream.runCollect, Effect.forkScoped);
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

    suite.effect(
        'removes the listeners already added when the application refuses another',
        Effect.fnUntraced(function* () {
            const { emitter, EventManager } = yield* FakePremierePro;
            const add = EventManager.addGlobalEventListener;
            const cause = new Error('closed host');
            const refuse = vi.fn<(name: string | number, listener: EventListener) => void>().mockThrow(cause);
            vi.spyOn(EventManager, 'addGlobalEventListener').mockImplementation((name, listener) => (name === 47 ? refuse : add)(name, listener));
            const failed = yield* PremierePro.events.pipe(Stream.runHead, Effect.flip);
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason._tag, failed.cause], ['Refused', cause]);
            assert.include(failed.subject, '47');
            assert.strictEqual(emitter.listenerCount(), 0);
        }),
    );
});
